/* [[js-split]]
   inventory.js is part 1. The rest live in inventory/ in name order:
     01_charts_evaluation.js - statistic pie - entries - evaluation station and report - graph hover
   /js/manager/bundle.js concatenates the index and these parts.
   [[/js-split]] */
var inventoryStatus = {
	loading: false
};


$(document).on('change', '.statistic_display', function() {
	var s = $(this);
	var app = s.closest('.appointment').attr('app');
	var val = s.val();
	// a measure carries its own calc (steps sum, weight average): apply it to the
	// calc select before the load, so the reading and the select agree
	var calc = s.closest('.appointment').find('.statistic_calc');
	var measures = {};
	try { measures = JSON.parse(calc.attr('data-measure_calc') || '{}'); } catch (e) {}
	if (measures[val] !== undefined) { calc.val(measures[val]); }
	settingSetter({ 'app': app, 'setting': 's_display', 'value': val });
	inventoryDetails(app);
});

$(document).on('change', '.statistic_calc', function() {
	var s = $(this);
	var app = s.closest('.appointment').attr('app');
	var val = s.val();
	// A measure remembers its own reading - steps is summed, weight averaged -
	// so changing the calc while a measure is shown records it for that measure
	// rather than moving the app's one setting. A base reading still sets s_calc.
	var measures = {};
	try { measures = JSON.parse(s.attr('data-measure_calc') || '{}'); } catch (e) {}
	var display = s.closest('.appointment').find('.statistic_display').val();
	if (display && measures[display] !== undefined) {
		settingSetter({ 'app': app, 'setting': 'measure_calc', 'subsetting': display, 'value': val });
	}
	else {
		settingSetter({ 'app': app, 'setting': 's_calc', 'value': val });
	}
	inventoryDetails(app);
});

$(document).on('click', '.statistic_lock', function() {
	var s = $(this);
	var app = s.attr('app');
	var lock = s.attr('locked');
	if (lock == 'on') {
		lock = 'off';
		s.removeClass('selected');
	}
	else {
		lock = 'on';
		s.addClass('selected');
	}
	s.attr('locked', lock);


	if (app == 'budget') {
		budgetInit({ new_settings: { 's_lock': lock } });
	}
	else {
		settingSetter({ 'app': app, 'setting': 's_lock', 'value': lock });
		inventoryDetails(app);
	}
});

$(document).on('change', '.statistic_visual', function() {
	var s = $(this);
	var app = s.closest('.appointment').attr('app');
	var val = s.val();
	settingSetter({ 'app': app, 'setting': 's_visual', 'value': val });
	inventoryDetails(app);
});

$(document).on('change','.statistic_scope_count', function() {
	var s = $(this);
	var val = s.val();
	var ir = s.closest('.appointment');
	var app = ir.attr('app');
	settingSetter({ 'app': app, 'setting': 's_scope_count', 'value': val });
	// a page is a page of these periods, so ask for the first one again
	settingSetter({ 'app': app, 'setting': 's_scope_page', 'value': 0 });
	ir.attr('scope_page', 0);
	inventoryDetails(app);
});

$(document).on('change','.statistic_movement', function() {
	var s = $(this);
	var app = s.closest('.appointment').attr('app');
	var sval = s.val();
	var val = JSON.stringify(sval);
	settingSetter({ 'app': app, 'setting': 's_movement', 'value': val });
	inventoryDetails(app);
});

function inventoryDetails(app) {
	var ir = $('.appointment[app="' + app + '"]');
	var iq = ir.find('.inventory_details');
	if (!iq.is(':visible')) {
		iq.html('<h1>Loading</h1>');
	}
	if (inventoryStatus.loading == true) {
	//	return;
	}
	inventoryStatus.loading = true;

	var sscv = ir.find('.statistic_scope_count').val();
	var sm = ir.find('.statistic_movement');
	var sdv = ir.find('.statistic_display').val();
	var sv = ir.find('.statistic_visual').val();
	var sc = ir.find('.statistic_calc').val();
	var sdl = ir.find('.statistic_lock').attr('locked');
	var smv = sm.val();
	var jsmv = JSON.stringify(smv);
	var smsT = sm.scrollTop();
	var s_scroll = iq.find('.statistic_graphs').scrollTop();
	var s_scroll_left = iq.find('.statistic_graphs').scrollLeft();
	$.ajax({
		url: '/manager/inventory/details',
		type: 'GET',
		data: { timestamp: jawnosApptPanelTimestamp(iq), time_machine: jawnosApptPanelTimeMachine(iq), app: app, scope_count: sscv, calc: sc, lock: sdl, display: sdv, visual: sv, movement: jsmv, s_scroll: s_scroll, page_scope: ir.attr('page_scope') },
		success: function(response) {
			// the request is done the moment the answer lands: clearing the flag here
			// keeps a draw that throws from leaving every page control silently deaf,
			// which is how a page with no data used to wedge the button and the swipes
			inventoryStatus.loading = false;
			if (iq.is(':visible')) {
				var new_s_scroll = iq.find('.statistic_graphs').scrollTop();

				iq.html(response.content);
				inventoryCellHints(iq, response);

				appointment_chron();
				scrollerFinder(iq);
				ir.find('.statistic_scope_count').val(sscv || response.settings.s_scope_count);
				ir.find('.statistic_display').val(sdv || response.settings.s_display);
				ir.attr('scope_page', response.scope_page || 0);
				ir.attr('scope_page_max', response.scope_page_max || 24);
				ir.find('.statistic_lock').attr('locked', response.settings.s_lock);
				if (response.settings.s_lock == 'on') {
					ir.find('.statistic_lock').addClass('selected');
				}
				else {
					ir.find('.statistic_lock').removeClass('selected');
				}
				ir.find('.statistic_movement').scrollTop(smsT);
				ir.find('.statistic_movement').val(smv || response.settings.s_movement);
				ir.find('.statistic_calc').val(sc || response.settings.s_calc);
				statisticGrapher(response);
				if (new_s_scroll != 0 && new_s_scroll != response.settings.s_scroll) {
					new_s_scroll = response.settings.s_scroll;
				}
				iq.find('.statistic_graphs').scrollTop(new_s_scroll);
				iq.find('.statistic_graphs').scrollLeft(s_scroll_left);

				appointment_chron();
			}
		}
	});
}

function inventoryDetailsUpdater() {
	$('.inventory_details').each(function(i,v) {
		var id = $(v);
		if (id.is(':visible')) {
			var app = id.closest('.appointment').attr('app');
			inventoryDetails(app);
		}
	});
}

// Sideways scrolling over a graph walks the rows along the timeline, one page
// of periods per gesture, which is how the history past the scope count is
// reached.  A trackpad sends sideways deltas of its own, a wheel mouse has
// none so it holds ctrl, and a finger swipes the graph.  The canvases are
// redrawn inside the details content, so the listeners are put back after
// every render.
var statistic_page_delta = 0;

function scrollerFinder(container) {
	container.find('.statistic_graph').each(function() {
		if (this.statistic_scroller) { return; }
		this.statistic_scroller = 1;
		this.addEventListener('wheel', statisticPageWheel, { passive: false });
		this.addEventListener('touchstart', statisticPageTouchStart, { passive: true });
		this.addEventListener('touchmove', statisticPageTouchMove, { passive: true });
	});
}

function statisticPageWheel(e) {
	var delta = e.deltaX || (e.shiftKey ? e.deltaY : 0);
	if (e.ctrlKey && !delta) {
		// a wheel mouse has no sideways motion, so ctrl and the wheel walk the
		// periods.  A trackpad pinch also sets ctrl, but its deltas are small
		// and fractional, so those stay with the browser's zoom
		if (e.deltaMode == 0 && Math.abs(e.deltaY) < 12) { return; }
		delta = e.deltaY;
	}
	if (!delta) { return; }
	var ir = $(this).closest('.appointment');
	if (ir.find('.statistic_visual').val() != 'historical') { return; }
	e.preventDefault();
	if (inventoryStatus.loading) { statistic_page_delta = 0; return; }
	statistic_page_delta = statistic_page_delta + delta;
	if (Math.abs(statistic_page_delta) < 60) { return; }
	// the older periods sit to the right, so scrolling that way walks back
	var step = statistic_page_delta > 0 ? 1 : -1;
	statistic_page_delta = 0;
	statisticPageStep(ir, step, $(this).attr('scope'));
}

function statisticPageTouchStart(e) {
	if (e.touches.length != 1) { this.statistic_touch = null; return; }
	var touch = e.touches[0];
	this.statistic_touch = { x: touch.clientX, y: touch.clientY };
}

function statisticPageTouchMove(e) {
	var start = this.statistic_touch;
	if (!start || e.touches.length != 1) { this.statistic_touch = null; return; }
	var touch = e.touches[0];
	var x = touch.clientX - start.x;
	var y = touch.clientY - start.y;
	if (Math.abs(x) < 50 || Math.abs(x) < Math.abs(y)) { return; }
	// one page per swipe: the start is cleared so the rest of the drag is quiet
	this.statistic_touch = null;
	var ir = $(this).closest('.appointment');
	if (ir.find('.statistic_visual').val() != 'historical') { return; }
	// dragging the graph to the left brings the older periods in from the right
	statisticPageStep(ir, x < 0 ? 1 : -1, $(this).attr('scope'));
}

// one page of periods along the timeline, clamped to what the scope allows;
// the canvas the gesture landed on names the unit the button speaks in
function statisticPageStep(ir, step, scope) {
	if (inventoryStatus.loading) { return; }
	var page = numeral(ir.attr('scope_page')).value() || 0;
	var max = numeral(ir.attr('scope_page_max')).value() || 24;
	var next = page + step;
	if (next > max) { next = max; }
	if (next < -max) { next = -max; }
	if (next == page) { return; }
	var app = ir.attr('app');
	ir.attr('scope_page', next);
	var writes = [ settingSetter({ 'app': app, 'setting': 's_scope_page', 'value': next }) ];
	if (scope) {
		ir.attr('page_scope', scope);
		// kept so a reload after the walk still says which unit the page is in
		writes.push(settingSetter({ 'app': app, 'setting': 's_page_scope', 'value': scope }));
	}
	// the page is only persisted by the setters and the render reads it back out
	// of the settings, so the fetch waits for the writes: fired together, the
	// render could return the page the walk just left and put the button back
	Promise.all(writes).then(function() {
		inventoryDetails(app);
	});
}

// the page button is the way back to now, however far a scroll or a swipe has
// walked: stepping back by the page it is showing lands on zero
$(document).on('click', '.statistic_page', function() {
	var ir = $(this).closest('.appointment');
	statisticPageStep(ir, -(numeral(ir.attr('scope_page')).value() || 0));
});

// a compact date for a window's own start, which is what the historical
// charts label their points with: the row names (3la, nex) say nothing about
// when the window is
function chartDate(date, scope) {
	var pad = function(value) { return (value < 10 ? '0' : '') + value; };
	var day = (date.getMonth() + 1) + '/' + date.getDate();
	if (scope == 'minute' || scope == 'hour') {
		return day + ' ' + pad(date.getHours()) + ':' + pad(date.getMinutes());
	}
	if (scope == 'month') {
		return date.getFullYear() + '-' + pad(date.getMonth() + 1);
	}
	if (scope == 'year') {
		return '' + date.getFullYear();
	}
	return day;
}

// The matrix can show the aggregate, not the dates it came from. Every cell
// already carries its range for the popup; turn it into the hover/long-press
// hint too, in the browser's own timezone. The running banner gets the same
// treatment for the moment it began.
function inventoryUiText(text) {
	return (typeof jawnosT === 'function') ? jawnosT(text) : text;
}
// A lookback row is a key (this, last, 9last); name it the way the matrix does
// so a chart tooltip reads '9 back' rather than the stored key.
function inventoryPeriodName(ts) {
	if (ts == 'this') { return inventoryUiText('Current'); }
	if (ts == 'last') { return inventoryUiText('Previous'); }
	if (ts == 'average') { return inventoryUiText('Average'); }
	if (ts == 'total') { return inventoryUiText('Total'); }
	var m = /^([0-9]+)last$/.exec(String(ts || ''));
	if (m) { return m[1] + ' ' + inventoryUiText('back'); }
	return format_name(ts);
}
function inventoryCellHints(container, data) {
	container.find('.statistic_entry').each(function() {
		var s = $(this);
		var scope = s.attr('scope') || '';
		var start = numeral(s.attr('start_timestamp')).value();
		var end = numeral(s.attr('end_timestamp')).value();
		var value = $.trim(s.text());
		var when = '';
		if (start) {
			when = chartDate(new Date(start), scope);
			if (end && end > start) { when += ' – ' + chartDate(new Date(end), scope); }
		}
		var hint = when ? (when + (value ? ': ' + value : '')) : value;
		if (hint) { s.attr('hint', hint); }
	});
	if (data && data.running && data.running.timestamp) {
		var since = new Date(Number(data.running.timestamp));
		container.find('.inventory_running_since').text(inventoryUiText('since') + ' ' + chartDate(since, 'minute'));
	}
}

// ---------------------------------------------------------------------------
// The inventory charts
//
// The trend, the bars and the wheel are drawn on the theme's own paper: the
// ink, the grid, the line, the bar fills and the tooltip come from the panel's
// CSS tokens, so a light or a dark desk draws the same figures legibly. Every
// chart shares the same y-scale and x-order, so a period is read across all
// three without hunting for it. Hovering names the exact dates and figures; a
// tap opens the period's own window like a tap on the cell does.
// ---------------------------------------------------------------------------

function inventoryCssRead(node, name, fallback) {
	var value = '';
	try {
		var styles = node && window.getComputedStyle ? window.getComputedStyle(node) : null;
		value = styles ? (styles.getPropertyValue(name) || '').trim() : '';
	} catch (e) { value = ''; }
	return value || fallback;
}

// the theme's own ink, line and panel for the canvas in hand: the panel's
// --inv-* tokens when it is on screen, the desk's own tokens otherwise (the
// period popup's canvas lives outside the panel)
function inventoryChartInk(node) {
	var el = node || document.body;
	var css = window.getComputedStyle(el);
	var body = window.getComputedStyle(document.body);
	var read = function(name, fallback) {
		var v = (css.getPropertyValue(name) || '').trim();
		if (!v) { v = (body.getPropertyValue(name) || '').trim(); }
		return v || fallback;
	};
	return {
		ink: read('--inv-ink', read('--ink', '#2b2f33')),
		muted: read('--inv-quiet-ink', read('--ink-muted', '#6b6f73')),
		line: read('--line', 'rgba(127,127,127,.35)'),
		panel: read('--panel', '#ffffff'),
		panel2: read('--panel-2', read('--panel', '#f4f5f7')),
		accent: read('--accent', '#3b7ddd'),
		good: read('--runway-good', '#2f7d4f'),
		bad: read('--runway-bad', '#b3453f'),
		font: (css.fontFamily && css.fontFamily.trim().length ? css.fontFamily : 'system-ui, sans-serif')
	};
}

// A budget colour is an older CSS colour name (lightgreen, pink, orange...);
// the panel's palette keys its tints by status slug. The same map lets a bar
// wear the same tint as the cell that shares its period.
var inventory_status_by_colour = {
	lightgreen: 'budgeted', pink: 'accomplished', orange: 'burnt_out',
	red: 'overkill', lightblue: 'achievable', yellow: 'neglected',
	gray: 'abandoned', grey: 'abandoned'
};

function inventoryStatusSlug(status, colour) {
	var slug = String(status || '').toLowerCase().replace(/[^a-z0-9]+/g, '_').replace(/^_+|_+$/g, '');
	var known = { budgeted: 1, accomplished: 1, burnt_out: 1, overkill: 1, achievable: 1, neglected: 1, abandoned: 1, paused: 1, no_data: 1 };
	if (known[slug]) { return slug; }
	return inventory_status_by_colour[String(colour || '').toLowerCase()] || slug;
}

function inventoryTone(node, budget) {
	if (!budget) { return null; }
	var slug = inventoryStatusSlug(budget.status, budget.colour);
	if (!slug) { return null; }
	var bg = inventoryCssRead(node, '--inv-' + slug + '-bg', '');
	var ink = inventoryCssRead(node, '--inv-' + slug + '-ink', '');
	if (!bg && !ink) { return null; }
	return { slug: slug, bg: bg, ink: ink };
}

function inventoryEscape(value) {
	return $('<div>').text(value == null ? '' : String(value)).html();
}

function inventoryCanvasContainer(g) {
	return $(g).closest('.inventory_details')[0] || $(g).closest('.statistic_info')[0] || document.body;
}

// Size the backing store to the screen's own pixels and hand back a context
// already scaled to CSS pixels, so a line is crisp on a retina panel instead
// of a stretched blur. The canvas must be visible: a hidden one measures zero.
function inventoryCanvasPaper(g) {
	var thick = window.devicePixelRatio || 1;
	var wide = Math.round($(g).width());
	var tall = Math.round(numeral($(g).css('height')).value());
	if (!wide || !tall) { return null; }
	$(g).attr({ width: Math.round(wide * thick), height: Math.round(tall * thick) });
	var ctx = g.getContext('2d');
	ctx.setTransform(thick, 0, 0, thick, 0, 0);
	ctx.clearRect(0, 0, wide, tall);
	return { ctx: ctx, wide: wide, tall: tall };
}

function inventoryRoundTop(ctx, x, y, w, h, r) {
	r = Math.min(r, w / 2, Math.max(0, h));
	ctx.beginPath();
	ctx.moveTo(x, y + h);
	ctx.lineTo(x, y + r);
	ctx.quadraticCurveTo(x, y, x + r, y);
	ctx.lineTo(x + w - r, y);
	ctx.quadraticCurveTo(x + w, y, x + w, y + r);
	ctx.lineTo(x + w, y + h);
	ctx.closePath();
}

function inventoryEmptyText(ctx, ink, wide, tall, text) {
	ctx.fillStyle = ink.muted;
	ctx.font = '400 12px ' + ink.font;
	ctx.textAlign = 'center';
	ctx.textBaseline = 'middle';
	ctx.fillText(text, wide / 2, tall / 2);
}

// A value written the way the measure reads: time in the desk's own duration
// words, money with its symbol, counts with separators.
function inventoryFormatValue(data, raw, display) {
	var v = numeral(raw).value();
	if (raw === undefined || raw === null || raw === '' || v === null || isNaN(v)) { return '–'; }
	if (display == 'duration') {
		if (typeof jawnosDurationText === 'function') { return jawnosDurationText(v / 1000); }
		return String(raw);
	}
	if (display == 'amount' || display == 'total') { return numeral(v).format('$0.00'); }
	if (display == 'occurences') { return numeral(v).format('0,0'); }
	var unit = (data && data.settings && data.settings.unit) ? data.settings.unit : '';
	var text = numeral(v).format('0.[00]');
	if (display == 'quantity' && unit) { text += ' ' + unit; }
	return text;
}

// The short form for an axis, where the full wording would crowd the plot.
function inventoryAxisValue(data, value) {
	var display = data && data.settings ? data.settings.s_display : '';
	if (display == 'duration') { return inventoryFormatValue(data, value, display); }
	if (display == 'amount' || display == 'total') {
		var v = Number(value) || 0, sign = v < 0 ? '-' : '', abs = Math.abs(v);
		if (abs >= 1000000) { return sign + '$' + (abs / 1000000).toFixed(abs >= 10000000 ? 0 : 1) + 'M'; }
		if (abs >= 1000) { return sign + '$' + (abs / 1000).toFixed(abs >= 10000 ? 0 : 1) + 'k'; }
		if (abs > 0 && abs < 10) { return sign + '$' + abs.toFixed(2); }
		return sign + '$' + Math.round(abs);
	}
	if (display == 'occurences') { return numeral(Number(value) || 0).format('0,0'); }
	return numeral(Number(value) || 0).format('0.[0]a');
}

// Round steps between the low and the high, so an axis reads 0 / 30m / 1h
// rather than whatever two extremes happened to be.
function inventoryTicks(low, high, want, display) {
	var range = high - low;
	if (!(range > 0)) { return [low]; }
	var rough = range / Math.max(2, want || 4);
	var step;
	if (display == 'duration') {
		var steps = [1000, 5000, 10000, 15000, 30000, 60000, 120000, 300000, 600000, 900000,
			1800000, 3600000, 7200000, 10800000, 21600000, 43200000, 86400000,
			172800000, 604800000, 1209600000, 2629800000];
		step = steps[steps.length - 1];
		for (var i = 0; i < steps.length; i++) {
			if (steps[i] >= rough) { step = steps[i]; break; }
		}
	}
	else {
		var power = Math.pow(10, Math.floor(Math.log(rough) / Math.LN10));
		step = power;
		$.each([1, 2, 2.5, 5, 10], function(i, multiple) {
			if (power * multiple >= rough) { step = power * multiple; return false; }
		});
	}
	var ticks = [];
	for (var v = Math.ceil(low / step) * step; v <= high + step * 0.0001; v += step) {
		ticks.push(v);
	}
	return ticks.length ? ticks : [low, high];
}

function inventoryScale(low, high, want, display) {
	if (!(high > low)) { high = low + 1; }
	var ticks = inventoryTicks(low, high, want, display);
	var step = ticks.length > 1 ? (ticks[1] - ticks[0]) : (high - low);
	var roof = ticks.length ? ticks[ticks.length - 1] : high;
	if (roof < high - 1e-9) { roof += step; ticks.push(roof); }
	return { low: low, high: roof, ticks: ticks };
}

var inventoryChartPad = { left: 46, right: 10, top: 12, bottom: 22 };

// The per-period values for one column, oldest first, with the cell each one
// came from. A period with no reading in that column keeps its slot (a null
// value) so a gap stays a gap and the bars keep time with the line.
function statisticSeries(data, unit) {
	var display = data.settings.s_display;
	var scopes = (data.scopes || []).filter(function(ts) { return ts != 'average' && ts != 'total'; });
	scopes.reverse();
	var out = [];
	scopes.forEach(function(ts) {
		var cell = data[ts] && data[ts][unit];
		var entry = { ts: ts, value: null, raw: null, cell: null, budget: null, start: 0, end: 0 };
		if (cell && typeof cell == 'object') {
			entry.cell = cell;
			entry.budget = cell.budget || null;
			entry.raw = cell[display];
			entry.start = numeral(cell.start_timestamp).value() || 0;
			entry.end = numeral(cell.end_timestamp).value() || 0;
			var v = numeral(entry.raw).value();
			if (entry.raw !== undefined && entry.raw !== null && entry.raw !== '' && v !== null && !isNaN(v)) { entry.value = v; }
		}
		out.push(entry);
	});
	return out;
}

function statisticLineModel(data, unit) {
	var display = data.settings.s_display;
	var series = statisticSeries(data, unit);
	var values = [];
	series.forEach(function(p) { if (p.value !== null) { values.push(p.value); } });
	var model = { unit: unit, display: display, series: series, hasValue: values.length > 0, low: 0, high: 1, ticks: [] };
	if (!values.length) { return model; }
	var min = Math.min.apply(null, values);
	var max = Math.max.apply(null, values);
	var low = Math.min(0, min);
	var high = max;
	if (high <= low) { high = low + 1; }
	// a little headroom above the peak, and zero stays the floor for a
	// non-negative reading so the heights compare as honestly as the bars do
	var scale = inventoryScale(low, high + (high - low) * .08, 4, display);
	model.low = scale.low;
	model.high = scale.high;
	model.ticks = scale.ticks;
	return model;
}

function statisticLinePaint(g, mark, hover) {
	var data = g.statistic_line_data;
	var model = g.statistic_model;
	if (!data || !model) { return; }
	var paper = inventoryCanvasPaper(g);
	if (!paper) { return; }
	var ctx = paper.ctx, wide = paper.wide, tall = paper.tall;
	var ink = inventoryChartInk(inventoryCanvasContainer(g));
	if (!model.hasValue) {
		inventoryEmptyText(ctx, ink, wide, tall, inventoryUiText('No data in this view.'));
		g.statistic_points = [];
		return;
	}
	var pad = inventoryChartPad;
	var plotW = Math.max(10, wide - pad.left - pad.right);
	var plotH = Math.max(10, tall - pad.top - pad.bottom);
	var range = model.high - model.low;
	var yOf = function(value) { return pad.top + plotH - ((value - model.low) / range) * plotH; };
	var n = model.series.length;
	if (!n) { g.statistic_points = []; return; }
	var xOf = function(i) { return pad.left + (plotW * (i + 0.5)) / n; };

	ctx.font = '400 10px ' + ink.font;
	ctx.textBaseline = 'middle';
	model.ticks.forEach(function(value) {
		var y = Math.round(yOf(value)) + 0.5;
		ctx.strokeStyle = ink.line;
		ctx.globalAlpha = .55;
		ctx.beginPath(); ctx.moveTo(pad.left, y); ctx.lineTo(wide - pad.right, y); ctx.stroke();
		ctx.globalAlpha = 1;
		ctx.fillStyle = ink.muted;
		ctx.textAlign = 'right';
		ctx.fillText(inventoryAxisValue(data, value), pad.left - 6, y);
	});

	var every = Math.max(1, Math.ceil(n / Math.max(2, Math.floor(plotW / 68))));
	ctx.fillStyle = ink.muted;
	ctx.textAlign = 'center';
	ctx.textBaseline = 'top';
	model.series.forEach(function(p, i) {
		if (!p.start || (i % every) !== 0) { return; }
		ctx.fillText(chartDate(new Date(p.start), model.unit), xOf(i), pad.top + plotH + 6);
	});

	// the app's own auto-calculated pace, when it lands on the chart, as a
	// quiet dashed line instead of the old arbitrary black threshold
	var auto = data.autocalc && data.autocalc[model.unit];
	var autoValue = auto ? numeral(auto.result).value() : null;
	if (autoValue && autoValue > 0 && autoValue >= model.low && autoValue <= model.high) {
		var ty = Math.round(yOf(autoValue)) + 0.5;
		ctx.save();
		ctx.strokeStyle = ink.muted;
		ctx.globalAlpha = .75;
		ctx.setLineDash([4, 4]);
		ctx.beginPath(); ctx.moveTo(pad.left, ty); ctx.lineTo(wide - pad.right, ty); ctx.stroke();
		ctx.restore();
		ctx.font = '500 10px ' + ink.font;
		ctx.fillStyle = ink.muted;
		ctx.textAlign = 'left';
		ctx.textBaseline = 'bottom';
		ctx.fillText(inventoryUiText('Auto-calc') + ' ' + auto.formatted_result, pad.left + 4, ty - 2);
	}

	// segments break on a null period, so a gap stays a gap rather than a
	// bridge across the missing window
	var segments = [];
	var segment = [];
	model.series.forEach(function(p, i) {
		if (p.value === null) {
			if (segment.length) { segments.push(segment); segment = []; }
			return;
		}
		segment.push({ x: xOf(i), y: yOf(p.value) });
	});
	if (segment.length) { segments.push(segment); }

	ctx.save();
	ctx.fillStyle = ink.accent;
	ctx.globalAlpha = .10;
	segments.forEach(function(seg) {
		if (seg.length < 2) { return; }
		ctx.beginPath();
		ctx.moveTo(seg[0].x, pad.top + plotH);
		seg.forEach(function(pt) { ctx.lineTo(pt.x, pt.y); });
		ctx.lineTo(seg[seg.length - 1].x, pad.top + plotH);
		ctx.closePath();
		ctx.fill();
	});
	ctx.restore();

	ctx.save();
	ctx.strokeStyle = ink.accent;
	ctx.lineWidth = 2;
	ctx.lineJoin = 'round';
	ctx.lineCap = 'round';
	segments.forEach(function(seg) {
		if (seg.length < 2) { return; }
		ctx.beginPath();
		seg.forEach(function(pt, i) { if (!i) { ctx.moveTo(pt.x, pt.y); } else { ctx.lineTo(pt.x, pt.y); } });
		ctx.stroke();
	});
	ctx.restore();

	if (hover >= 0 && hover < n && model.series[hover].value !== null) {
		var hx = xOf(hover);
		ctx.save();
		ctx.strokeStyle = ink.line;
		ctx.lineWidth = 1;
		ctx.setLineDash([3, 3]);
		ctx.beginPath(); ctx.moveTo(hx, pad.top); ctx.lineTo(hx, pad.top + plotH); ctx.stroke();
		ctx.restore();
	}

	model.series.forEach(function(p, i) {
		if (p.value === null) { return; }
		var x = xOf(i), y = yOf(p.value);
		var on = (hover === i);
		ctx.beginPath();
		ctx.arc(x, y, on ? 4 : 2.2, 0, Math.PI * 2);
		ctx.fillStyle = on ? ink.accent : ink.panel;
		ctx.strokeStyle = ink.accent;
		ctx.lineWidth = on ? 2 : 1.4;
		ctx.fill();
		ctx.stroke();
	});

	if (mark) {
		model.series.forEach(function(p, i) {
			if (p.value === null || !p.start || p.start != mark) { return; }
			ctx.beginPath();
			ctx.arc(xOf(i), yOf(p.value), 6, 0, Math.PI * 2);
			ctx.strokeStyle = ink.ink;
			ctx.lineWidth = 2;
			ctx.stroke();
		});
	}

	g.statistic_points = model.series.map(function(p, i) {
		return {
			index: i, x: xOf(i), y: p.value === null ? null : yOf(p.value),
			ts: p.ts, scope: model.unit, value: p.value, raw: p.raw, cell: p.cell,
			budget: p.budget, start: p.start, end: p.end
		};
	});
}

function statisticGrapher(data, canvasId, mark) {
	// one trend at a time, its unit chosen, rather than a strip of canvases in
	// their own sideways scroll the pointer kept snagging on
	var units = canvasId ? data.time_lengths : [statisticUnit(data)];
	$.each(units, function(u, tl) {
		var id = canvasId || data.app + '_line_graph';
		var g = document.getElementById(id);
		if (!g || !g.getContext) { return; }
		g.statistic_line_data = data;
		g.statistic_line_unit = tl;
		g.statistic_line_mark = mark;
		g.statistic_canvas_id = canvasId;
		g.statistic_display = data.settings.s_display;
		g.statistic_hover = -1;
		g.statistic_model = statisticLineModel(data, tl);
		statisticLinePaint(g, mark, -1);
		// a panel or window resize redraws this trend at its new size, with the
		// same data this pass was given
		jawnosCanvasResizeWatch(g, function() { statisticGrapher(data, canvasId, mark); });
	});
	if (!canvasId) {
		statisticData[data.app] = data;
		statisticRedrawCharts(data.app);
		// the fresh controls wear the choices already made
		var wind = $('.wind[app="' + data.app + '"]');
		wind.find('.statistic_chart_unit').val(statisticUnit(data));
		wind.find('.statistic_pie_by').val(statistic_pie_by);
	}
}

// the last response per app, so the chart controls can redraw without a reload
var statisticData = {};
var statistic_chart_unit = localStorage.getItem('inventory_chart_unit') || '';
// 'period' was the old default, when the wheel sorted the page of periods by
// size; the wheel is now a share of the scope on screen
var statistic_pie_by = localStorage.getItem('inventory_pie_by') || 'scope';
if (statistic_pie_by == 'period') { statistic_pie_by = 'scope'; }

// the unit the trend and the bars read in: the chosen one, else the unit the page
// was walked in, else days
function statisticUnit(data) {
	if (statistic_chart_unit && $.inArray(statistic_chart_unit, data.time_lengths) >= 0) { return statistic_chart_unit; }
	if (data.page_scope && $.inArray(data.page_scope, data.time_lengths) >= 0) { return data.page_scope; }
	return ($.inArray('day', data.time_lengths) >= 0) ? 'day' : data.time_lengths[0];
}
// The chart captions name the measure, the unit and the scope the wheel is a
// share of, so the three drawings do not have to be inferred from their axes.
function statisticChartCaptions(data) {
	var ir = $('.appointment[app="' + data.app + '"]');
	var unit = statisticUnit(data);
	var display = data.settings.s_display || '';
	var displayLabel = inventoryUiText(display);
	var unitLabel = inventoryUiText(unit);
	if (displayLabel) { displayLabel = displayLabel.charAt(0).toUpperCase() + displayLabel.slice(1); }
	if (unitLabel) { unitLabel = unitLabel.charAt(0).toUpperCase() + unitLabel.slice(1); }
	ir.find('.statistic_graph_caption').text(displayLabel + ' · ' + unitLabel);
	var caption;
	if (statistic_pie_by == 'hour') { caption = inventoryUiText('by hour'); }
	else if (statistic_pie_by == 'weekday') { caption = inventoryUiText('by weekday'); }
	else { caption = inventoryUiText('This') + ' ' + inventoryUiText(unit); }
	ir.find('.statistic_pie_caption').text(caption);
}
function statisticRedrawCharts(app) {
	var data = statisticData[app];
	if (!data) { return; }
	statisticChartCaptions(data);
	// the trend is redrawn by the graph pass; the bar and pie read the same data
	statisticBars(data, statisticUnit(data));
	statisticPie(data, statisticUnit(data), statistic_pie_by);
}
$(document).on('change', '.statistic_chart_unit', function() {
	statistic_chart_unit = $(this).val() || '';
	localStorage.setItem('inventory_chart_unit', statistic_chart_unit);
	var ir = $(this).closest('.appointment');
	ir.find('.statistic_graph').attr('scope', statistic_chart_unit);
	var app = ir.attr('app');
	if (statisticData[app]) {
		statisticGrapher(statisticData[app]);
	}
});
$(document).on('change', '.statistic_pie_by', function() {
	statistic_pie_by = $(this).val() || 'scope';
	localStorage.setItem('inventory_pie_by', statistic_pie_by);
	statisticRedrawCharts($(this).closest('.appointment').attr('app'));
});

function statisticBarsModel(data, unit) {
	var display = data.settings.s_display;
	var series = statisticSeries(data, unit);
	var values = [];
	series.forEach(function(p) { if (p.value !== null) { values.push(p.value); } });
	var model = { unit: unit, display: display, series: series, hasValue: values.length > 0, low: 0, high: 1, ticks: [] };
	if (!values.length) { return model; }
	var min = Math.min.apply(null, values);
	var max = Math.max.apply(null, values);
	var low = Math.min(0, min);
	var high = max;
	if (high <= low) { high = low + 1; }
	var scale = inventoryScale(low, high, 3, display);
	model.low = scale.low;
	model.high = scale.high;
	model.ticks = scale.ticks;
	return model;
}

function statisticBarsPaint(g, hover) {
	var data = g.statistic_bars_data;
	var model = g.statistic_bars_model;
	if (!data || !model) { return; }
	var paper = inventoryCanvasPaper(g);
	if (!paper) { return; }
	var ctx = paper.ctx, wide = paper.wide, tall = paper.tall;
	var container = inventoryCanvasContainer(g);
	var ink = inventoryChartInk(container);
	if (!model.hasValue) {
		inventoryEmptyText(ctx, ink, wide, tall, inventoryUiText('No data in this view.'));
		g.statistic_bars = [];
		return;
	}
	var pad = inventoryChartPad;
	var plotW = Math.max(10, wide - pad.left - pad.right);
	var plotH = Math.max(10, tall - pad.top - pad.bottom);
	var range = model.high - model.low;
	var yOf = function(value) { return pad.top + plotH - ((value - model.low) / range) * plotH; };
	var n = model.series.length;
	if (!n) { g.statistic_bars = []; return; }
	var step = plotW / n;
	var xOf = function(i) { return pad.left + step * (i + 0.5); };

	ctx.font = '400 10px ' + ink.font;
	ctx.textBaseline = 'middle';
	model.ticks.forEach(function(value) {
		var y = Math.round(yOf(value)) + 0.5;
		ctx.strokeStyle = ink.line;
		ctx.globalAlpha = .55;
		ctx.beginPath(); ctx.moveTo(pad.left, y); ctx.lineTo(wide - pad.right, y); ctx.stroke();
		ctx.globalAlpha = 1;
		ctx.fillStyle = ink.muted;
		ctx.textAlign = 'right';
		ctx.fillText(inventoryAxisValue(data, value), pad.left - 6, y);
	});

	var every = Math.max(1, Math.ceil(n / Math.max(2, Math.floor(plotW / 68))));
	ctx.fillStyle = ink.muted;
	ctx.textAlign = 'center';
	ctx.textBaseline = 'top';
	model.series.forEach(function(p, i) {
		if (!p.start || (i % every) !== 0) { return; }
		ctx.fillText(chartDate(new Date(p.start), model.unit), xOf(i), pad.top + plotH + 6);
	});

	var zeroY = yOf(0);
	var bw = Math.max(2, Math.min(26, step * 0.62));
	if (hover >= 0 && hover < n) {
		ctx.save();
		ctx.fillStyle = ink.accent;
		ctx.globalAlpha = .08;
		ctx.fillRect(pad.left + step * hover, pad.top, step, plotH);
		ctx.restore();
	}
	model.series.forEach(function(p, i) {
		if (p.value === null) { return; }
		var x = xOf(i);
		var tone = inventoryTone(container, p.budget);
		var colour = (tone && tone.ink) ? tone.ink : ink.accent;
		var y = yOf(p.value);
		var h = Math.max(1, Math.abs(y - zeroY));
		ctx.save();
		ctx.globalAlpha = (hover === i) ? 1 : .82;
		ctx.fillStyle = colour;
		if (p.value >= 0) {
			inventoryRoundTop(ctx, x - bw / 2, zeroY - h, bw, h, Math.min(4, bw / 2));
		}
		else {
			ctx.beginPath();
			ctx.rect(x - bw / 2, zeroY, bw, h);
		}
		ctx.fill();
		ctx.restore();
	});

	ctx.strokeStyle = ink.line;
	ctx.lineWidth = 1;
	ctx.beginPath();
	ctx.moveTo(pad.left, Math.round(zeroY) + .5);
	ctx.lineTo(wide - pad.right, Math.round(zeroY) + .5);
	ctx.stroke();

	g.statistic_bars = model.series.map(function(p, i) {
		return {
			index: i, x: xOf(i), half: step / 2, ts: p.ts, scope: model.unit,
			value: p.value, raw: p.raw, cell: p.cell, budget: p.budget,
			start: p.start, end: p.end
		};
	});
}

function statisticBars(data, unit) {
	var g = document.getElementById(data.app + '_bars_graph');
	if (!g || !g.getContext) { return; }
	g.statistic_bars_data = data;
	g.statistic_bars_unit = unit;
	g.statistic_bars_model = statisticBarsModel(data, unit);
	g.statistic_bars_hover = -1;
	statisticBarsPaint(g, -1);
	jawnosCanvasResizeWatch(g, function() { statisticBars(data, unit); });
}

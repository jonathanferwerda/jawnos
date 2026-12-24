/* [[js-split]]
   budget.js is part 1. The rest live in budget/ in name order:
     01_reconcile_payables.js - display save delete - bank import and reconcile - payables - journal rebuild
     02_runway.js             - the Runway chart and its period detail
   The appointment view's budget light is core (public/js/manager/budget_light.js),
   not part of this lazy chunk: a view opens it without the Budget app.
   /js/manager/bundle.js concatenates the index and these parts.
   [[/js-split]] */

var budgetConfigTimeout;
var timeStops = [];
var budgetChartResponse = null;
var budgetChartHover = -1;

// The money records belong to the server and stay page-wide: two Budget windows
// read the same accounts, journals and settings. What belongs to one window - 
// its chart stops, the account lines it hid, the settings panel and its scroll -
// is kept in budgetWindows under that window's `.wind` id. The first window
// adopts the old globals, so a single window behaves exactly as it did.
var budgetWindows = {};
var budgetWindowsSeeded = false;

function budgetNewState() {
	return {
		id: '',
		configTimeout: null,
		chartResponse: null,
		chartKind: 'balances',
		chartModel: null,
		hover: -1,
		timeStops: [],
		settingsOpen: false,
		scrollTop: 0,
		period: null,
		display: null,
		renderedAt: 0
	};
}

function budgetWind(el) {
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

function budgetFrontWindow() {
	var pick = $();
	var z = -Infinity;
	$('.wind[app="budget"]').each(function() {
		var v = $(this);
		if (typeof jawnosWindowOnScreen === 'function' && !jawnosWindowOnScreen(this)) { return; }
		var n = parseInt(v.css('z-index'), 10);
		if (isNaN(n)) { n = 0; }
		if (!pick.length || n >= z) { z = n; pick = v; }
	});
	return pick.length ? pick : $('.wind[app="budget"]').last();
}

function budgetWindowFor(el) {
	var w = budgetWind(el);
	if (w.length) { return w; }
	var active = document.activeElement;
	if (active) {
		w = budgetWind(active);
		if (w.length) { return w; }
	}
	return budgetFrontWindow();
}

function budgetState(win) {
	var w = budgetWind(win);
	var id = w.length ? (w.attr('id') || '') : '';
	if (!id) { return null; }
	if (!budgetWindows[id]) {
		var st = budgetNewState();
		if (!budgetWindowsSeeded) {
			st.configTimeout = budgetConfigTimeout;
			st.chartResponse = budgetChartResponse;
			st.hover = budgetChartHover;
			st.timeStops = timeStops;
			budgetWindowsSeeded = true;
		}
		st.id = id;
		budgetWindows[id] = st;
	}
	return budgetWindows[id];
}

var budgetScratch = null;
function budgetScratchState() {
	if (!budgetScratch) { budgetScratch = budgetNewState(); }
	return budgetScratch;
}

// A selector inside the window. A leading `#` uses the window's own
// querySelectorAll, because a bare id selector would reach the first copy on
// the page (two windows repeat the inner ids on purpose).
function budgetSelect(win, selector) {
	var w = budgetWind(win);
	if (!w.length) { return $(); }
	if (selector.charAt(0) === '#') {
		return $(w[0].querySelectorAll(selector));
	}
	return w.find(selector);
}

// The app's inner root is #budget_<timestamp>; the window's stamp names it.
function budgetRoot(win) {
	var w = budgetWind(win);
	if (!w.length) { return $(); }
	var stamp = w.attr('timestamp') || '';
	var root = stamp ? budgetSelect(w, '#budget_' + stamp) : $();
	return root.length ? root : w.find('[id^="budget_"]').first();
}

function budgetResponseWindow(response) {
	var html = (response && typeof response === 'object' && response.html) ? response.html : response;
	var id = '';
	try {
		var template = document.createElement('template');
		template.innerHTML = String(html || '');
		var kids = template.content.children;
		for (var i = 0; i < kids.length; i++) {
			if (kids[i].classList && kids[i].classList.contains('wind')) {
				id = kids[i].getAttribute('id') || '';
				break;
			}
		}
	}
	catch (e) { id = ''; }
	var found = id ? document.getElementById(id) : null;
	return found ? $(found) : $();
}

$(document).on('click', '#budget, #budget_refresh', function() {
	// The start-menu icon opens a fresh window; a refresh inside one stays there.
	if (this.id == 'budget') { budgetInit(null, null, { fresh: true }); }
	else { budgetInit(null, this); }
});

function budgetInit(data, win, opts) {
	data = data || {};
	opts = opts || {};
	var source = budgetWind(win) || (data.window ? budgetWind(data.window) : $());
	if (!source.length && !opts.fresh) { source = budgetWindowFor(); }
	if (opts.fresh) { source = $(); }
	var sourceState = source.length ? budgetState(source) : null;
	var root = source.length ? budgetRoot(source) : $();
	var settingsVisibility = root.length ? budgetSelect(source, '#budget_settings').is(':visible') : false;
	var scrollTop = root.length ? root.scrollTop() : 0;
	if (sourceState) {
		sourceState.settingsOpen = settingsVisibility;
		sourceState.scrollTop = scrollTop;
	}
	var new_settings = data['new_settings'] || {};
	var jnew_settings = JSON.stringify(new_settings);
	var adata = deloreanBringer();
	adata['new_settings'] = jnew_settings;
	// a click on a chart names the window outright, so the press opens the period
	// it pointed at without rewriting the scope the person set. A live refresh
	// re-reads the same display and period the window is already showing.
	var reqPeriod = (data.period && data.period.start && data.period.end) ? data.period : ((opts.live && sourceState) ? sourceState.period : null);
	var reqDisplay = data.display || ((opts.live && sourceState) ? sourceState.display : null);
	if (reqDisplay) { adata['display'] = reqDisplay; }
	if (reqPeriod && reqPeriod.start && reqPeriod.end) {
		adata['period_start'] = Math.round(reqPeriod.start);
		adata['period_end'] = Math.round(reqPeriod.end);
	}
	$.ajax({
		url: '/manager/budget',
		type: 'GET',
		data: adata,
		success: function(response) {
			windowMaker(response.html, null, source.length ? source : null);
			var target = budgetResponseWindow(response.html);
			if (source.length) { target = source; }
			if (!target.length) { target = source.length ? source : budgetWindowFor(); }
			var st = budgetState(target) || budgetScratchState();
			st.period = reqPeriod || null;
			st.display = reqDisplay || null;
			st.renderedAt = Date.now();
			var jdata = JSON.stringify(response);
			budgetSelect(target, '#budget_json_data').text(jdata);
			if (settingsVisibility || st.settingsOpen) { budgetSelect(target, '#budget_settings').show(); }
			budgetAccountCanvasWriter(response, target);
			if (typeof budgetRunwayWriter === 'function') { budgetRunwayWriter(response); }
			if (typeof budgetShareLoad === 'function') { budgetShareLoad(target); }
			var newRoot = budgetRoot(target);
			if (newRoot.length && scrollTop) { newRoot.scrollTop(scrollTop); }
		}
	});
}

// A live push names no window: every open Accounting window re-reads the
// statement in place. Rapid pushes (a merge or reconcile writing many rows,
// or a local press whose own budgetInit already redrew) collapse to one pass,
// and a window rendered in the last moment is left alone because it already
// holds the state the push is announcing.
var budgetLiveRefreshTimer = null;

function budgetLiveRefresh() {
	clearTimeout(budgetLiveRefreshTimer);
	budgetLiveRefreshTimer = setTimeout(function() {
		budgetLiveRefreshTimer = null;
		$('.wind[app="budget"]').each(function() {
			var st = budgetState(this);
			if (st && st.renderedAt && (Date.now() - st.renderedAt) < 400) { return; }
			budgetInit(null, this, { live: true });
		});
	}, 120);
}

// ---------------------------------------------------------------------------
// The statement's balance chart
//
// The old chart drew its lines straight onto a 150-pixel buffer stretched to the
// window, in black, with no axis, and never cleared itself, so every redraw ran
// on top of the last one. It is drawn on the theme's own paper now: the ink, the
// grid and the money labels come from the theme, each account keeps its colour,
// and the chart is rebuilt from its data on every pass. A click opens the period
// under the pointer, which the hover was only describing.
// ---------------------------------------------------------------------------

var budgetChartPad = { left: 62, right: 14, top: 14, bottom: 24 };

function budgetChartInk() {
	var css = window.getComputedStyle(document.body);
	var read = function(name, fallback) {
		var value = css.getPropertyValue(name);
		return (value && value.trim().length) ? value.trim() : fallback;
	};
	return {
		ink: read('--ink', '#111417'),
		muted: read('--ink-muted', '#61666d'),
		line: read('--line', '#d7d9de'),
		panel: read('--panel', '#ffffff'),
		accent: read('--accent', '#3b7ddd'),
		good: read('--runway-good', '#2f7d4f'),
		bad: read('--runway-bad', '#b3453f'),
		font: (css.fontFamily && css.fontFamily.trim().length) ? css.fontFamily : 'sans-serif'
	};
}

// Size the drawing buffer to the screen's own pixels and hand back a context
// already scaled to CSS pixels, so a line is crisp on a retina panel instead of
// a stretched blur. The canvas must be visible: a hidden element measures zero.
function budgetChartPaper(canvas) {
	var wide = Math.round($(canvas).width());
	var tall = Math.round(numeral($(canvas).css('height')).value());
	if (!wide || !tall) { return null; }
	var thick = window.devicePixelRatio || 1;
	canvas.width = Math.round(wide * thick);
	canvas.height = Math.round(tall * thick);
	var ctx = canvas.getContext('2d');
	ctx.setTransform(thick, 0, 0, thick, 0, 0);
	ctx.clearRect(0, 0, wide, tall);
	return { ctx: ctx, wide: wide, tall: tall };
}

// A short figure for an axis, where cents are noise.
function budgetMoney(value) {
	var v = numeral(value).value() || 0;
	var sign = v < 0 ? '-' : '';
	var abs = Math.abs(v);
	if (abs >= 1000000) { return sign + '$' + (abs / 1000000).toFixed(abs >= 10000000 ? 0 : 1) + 'M'; }
	if (abs >= 1000) { return sign + '$' + (abs / 1000).toFixed(abs >= 10000 ? 0 : 1) + 'k'; }
	// below ten dollars the cents are the reading, not noise
	if (abs > 0 && abs < 10) { return sign + '$' + abs.toFixed(2); }
	return sign + '$' + Math.round(abs);
}

function budgetMoneyFull(value) {
	return numeral(value || 0).format('$0.00');
}

// A handful of round steps between the low and the high, so an axis reads
// $0 / $500 / $1,000 rather than whatever two extremes happened to be.
function budgetTicks(low, high, want) {
	var range = high - low;
	if (!(range > 0)) { return [low]; }
	var rough = range / Math.max(2, want || 4);
	var power = Math.pow(10, Math.floor(Math.log(rough) / Math.LN10));
	var step = power;
	$.each([1, 2, 2.5, 5, 10], function(i, multiple) {
		if (power * multiple >= rough) { step = power * multiple; return false; }
	});
	var ticks = [];
	for (var v = Math.ceil(low / step) * step; v <= high + step * 0.0001; v += step) {
		ticks.push(v);
	}
	return ticks.length ? ticks : [low, high];
}

function budgetChartLabel(timestamp, span) {
	var d = new Date(numeral(timestamp).value());
	if (!(d.getTime())) { return ''; }
	if (span > 0 && span < 2 * 86400000) {
		return d.toLocaleTimeString(undefined, { hour: 'numeric', minute: '2-digit' });
	}
	if (span > 0 && span < 400 * 86400000) {
		return d.toLocaleDateString(undefined, { month: 'short', day: 'numeric' });
	}
	return d.toLocaleDateString(undefined, { month: 'short', year: 'numeric' });
}

// The pointer in the canvas's own pixels, and on the screen for a fixed tip.
function budgetChartPointer(canvas, event) {
	var box = canvas.getBoundingClientRect();
	var original = event.originalEvent || event;
	var touch = (original.targetTouches && original.targetTouches.length) ? original.targetTouches[0] : original;
	return {
		x: touch.clientX - box.left,
		y: touch.clientY - box.top,
		clientX: touch.clientX,
		clientY: touch.clientY
	};
}

// Which bucket the pointer is over, for a chart whose stops share one width.
function budgetChartIndex(canvas, event, count) {
	var point = budgetChartPointer(canvas, event);
	var plot = Math.max(10, Math.round($(canvas).width()) - budgetChartPad.left - budgetChartPad.right);
	var index = Math.floor(((point.x - budgetChartPad.left) / plot) * count);
	if (index < 0) { index = 0; }
	if (index >= count) { index = count - 1; }
	return { index: index, point: point };
}

// Keep a tip inside the window, on whichever side of the pointer has room.
function budgetTipShow(win, selector, html, point) {
	var tip = budgetSelect(win, selector);
	tip.html(html).show();
	var wide = tip.outerWidth();
	var tall = tip.outerHeight();
	var left = point.clientX + 16;
	var top = point.clientY + 12;
	if (left + wide > $(window).width() - 8) { left = point.clientX - wide - 16; }
	if (top + tall > $(window).height() - 8) { top = $(window).height() - tall - 8; }
	if (left < 8) { left = 8; }
	if (top < 8) { top = 8; }
	tip.css({ left: left, top: top });
}

function budgetChartKind(st) {
	return (st && st.chartKind) ? st.chartKind : 'balances';
}

function budgetChartAttr(value) {
	return budgetTipEscape(value).replace(/"/g, '&quot;');
}

function budgetChartSyncPills(win, kind) {
	budgetSelect(win, '.budget_chart_pill').each(function() {
		var on = $(this).attr('data-budget-chart') === kind;
		$(this).toggleClass('budget_chart_pill_on', on).attr('aria-pressed', on ? 'true' : 'false');
	});
}

function budgetChartToggleAccount(win, name) {
	if (!name || name === 'total') { return; }
	var w = budgetWind(win);
	var st = budgetState(w);
	if (!st || !st.chartResponse || !st.chartResponse.accounts) { return; }
	var account = st.chartResponse.accounts[name];
	if (!account) { return; }
	account.graphable = (account.graphable === 'no') ? 'yes' : 'no';
	var off = account.graphable === 'no';
	budgetSelect(w, '.budget_account').each(function() {
		if ($(this).attr('account') !== name) { return; }
		$(this).toggleClass('budget_account_off', off).attr('aria-pressed', off ? 'false' : 'true');
	});
	budgetSelect(w, '.budget_legend_toggle').each(function() {
		if ($(this).attr('data-account') !== name) { return; }
		$(this).toggleClass('budget_legend_off', off).attr('aria-pressed', off ? 'false' : 'true');
	});
	budgetAccountCanvasWriter(st.chartResponse, w);
}

function budgetChartBuild(response, st, win) {
	var increments = Math.round(numeral(budgetSelect(win, '.budget_config[config="increments"]').val()).value() || 30);
	if (!(increments > 0)) { increments = 30; }
	var start = numeral(response.start).value() || 0;
	var end = numeral(response.end).value() || 0;
	var span = end - start;
	var allotment = span / increments;
	var model = {
		increments: increments, start: start, end: end, span: span, allotment: allotment,
		stops: [], series: [], totals: [], low: 0, high: 0, hasBalances: false,
		netLow: 0, netHigh: 0, hasNet: false,
		spending: [], spendingTotal: 0, hasSpending: false
	};
	if (!(span > 0) || !(allotment > 0)) { return model; }
	for (var i = 0; i < increments; i++) {
		model.stops.push({
			start: start + allotment * i,
			end: (i === increments - 1) ? end : (start + allotment * (i + 1) - 1),
			series: {}, total: 0, in: 0, out: 0, net: 0
		});
	}
	var accounts = response.accounts || {};
	$.each(accounts, function(name, account) {
		if (!account || name === 'all' || name === 'gallery') { return; }
		var journals = account.journals || [];
		if (!journals.length && !numeral(account.starting_balance).value()) { return; }
		var value = numeral(account.starting_balance || 0).value() || 0;
		var at = 0;
		var points = [];
		for (var s = 0; s < model.stops.length; s++) {
			while (at < journals.length && numeral(journals[at].timestamp).value() <= model.stops[s].end) {
				value = numeral(journals[at].amount).value() || 0;
				at++;
			}
			points.push(value);
			model.stops[s].series[name] = value;
			if (value < model.low) { model.low = value; }
			if (value > model.high) { model.high = value; }
			if (value) { model.hasBalances = true; }
		}
		if (journals.length) { model.hasBalances = true; }
		model.series.push({ name: name, account: account, points: points });
	});
	for (var t = 0; t < model.stops.length; t++) {
		var sum = 0;
		$.each(model.series, function(i, row) { sum += row.points[t] || 0; });
		model.totals.push(sum);
		model.stops[t].total = sum;
		if (sum < model.low) { model.low = sum; }
		if (sum > model.high) { model.high = sum; }
	}
	var spending = {};
	var txns = response.transactions || [];
	for (var x = 0; x < txns.length; x++) {
		var tr = txns[x];
		if (!tr) { continue; }
		var movement = tr.movement || '';
		if (movement === 'inventory' || movement === 'transfer') { continue; }
		var ts = numeral(tr.timestamp).value() || 0;
		if (ts < start || ts > end) { continue; }
		var total = numeral(tr.total).value() || 0;
		if (!total) { continue; }
		var idx = Math.floor((ts - start) / allotment);
		if (idx < 0) { idx = 0; }
		if (idx >= increments) { idx = increments - 1; }
		var stop = model.stops[idx];
		stop.net += total;
		if (total > 0) { stop.in += total; } else { stop.out += total; }
		if (stop.net < model.netLow) { model.netLow = stop.net; }
		if (stop.net > model.netHigh) { model.netHigh = stop.net; }
		if (total < 0) {
			var app = tr.app || 'unknown';
			spending[app] = (spending[app] || 0) - total;
		}
	}
	$.each(model.stops, function(i, stop) {
		if (stop.in || stop.out || stop.net) { model.hasNet = true; }
	});
	var rows = [];
	$.each(spending, function(app, amount) {
		if (amount > 0.004) { rows.push({ app: app, amount: amount }); model.spendingTotal += amount; }
	});
	rows.sort(function(a, b) { return b.amount - a.amount; });
	if (rows.length > 8) {
		var other = 0;
		for (var r = 8; r < rows.length; r++) { other += rows[r].amount; }
		rows = rows.slice(0, 8);
		rows.push({ app: jawnosT('Other'), amount: other, other: true });
	}
	model.spending = rows;
	model.hasSpending = rows.length > 0;
	return model;
}

function budgetAccountCanvasWriter(response, win) {
	if (!response) { return; }
	var w = budgetWindowFor(win);
	var g = budgetSelect(w, '#budget_account_canvas')[0];
	var st = budgetState(w) || budgetScratchState();
	st.chartResponse = response;
	budgetChartResponse = response;
	if (!g || !g.getContext) { return; }
	if (!response.accounts) { response.accounts = {}; }
	st.chartModel = budgetChartBuild(response, st, w);
	st.timeStops = st.chartModel.stops || [];
	timeStops = st.timeStops;
	st.hover = -1;
	budgetChartSyncPills(w, budgetChartKind(st));
	budgetChartLegend(w, st);
	budgetChartPaint(w);
	jawnosCanvasResizeWatch(g, function() {
		var owner = budgetWindowFor(g);
		var state = budgetState(owner);
		if (state && state.chartResponse) { budgetAccountCanvasWriter(state.chartResponse, owner); return; }
		if (budgetChartResponse) { budgetAccountCanvasWriter(budgetChartResponse); }
	});
}

function budgetChartEmpty(ctx, wide, tall, ink, text) {
	ctx.fillStyle = ink.muted;
	ctx.font = '400 13px ' + ink.font;
	ctx.textAlign = 'center';
	ctx.textBaseline = 'middle';
	ctx.fillText(text, wide / 2, tall / 2);
}

function budgetChartDrawTimeFrame(ctx, wide, tall, ink, model, low, high, yOf, xOf) {
	var pad = budgetChartPad;
	var plotW = Math.max(10, wide - pad.left - pad.right);
	var plotH = Math.max(10, tall - pad.top - pad.bottom);
	ctx.font = '400 10px ' + ink.font;
	ctx.textBaseline = 'middle';
	$.each(budgetTicks(low, high, 4), function(i, value) {
		var gy = Math.round(yOf(value)) + 0.5;
		ctx.strokeStyle = ink.line;
		ctx.globalAlpha = 0.55;
		ctx.beginPath();
		ctx.moveTo(pad.left, gy);
		ctx.lineTo(wide - pad.right, gy);
		ctx.stroke();
		ctx.globalAlpha = 1;
		ctx.fillStyle = ink.muted;
		ctx.textAlign = 'right';
		ctx.fillText(budgetMoney(value), pad.left - 8, gy);
	});
	if (low < 0 && high > 0) {
		ctx.strokeStyle = ink.ink;
		ctx.globalAlpha = 0.35;
		ctx.beginPath();
		ctx.moveTo(pad.left, Math.round(yOf(0)) + 0.5);
		ctx.lineTo(wide - pad.right, Math.round(yOf(0)) + 0.5);
		ctx.stroke();
		ctx.globalAlpha = 1;
	}
	var every = Math.max(1, Math.ceil(model.increments / Math.max(2, Math.floor(plotW / 90))));
	ctx.fillStyle = ink.muted;
	ctx.textAlign = 'center';
	ctx.textBaseline = 'top';
	for (var label = 0; label < model.increments; label += every) {
		ctx.fillText(budgetChartLabel(model.stops[label].start, model.span), xOf(label), pad.top + plotH + 7);
	}
}

function budgetChartPaint(w) {
	var win = budgetWind(w);
	var g = budgetSelect(win, '#budget_account_canvas')[0];
	if (!g || !g.getContext) { return; }
	var st = budgetState(win) || budgetScratchState();
	var kind = budgetChartKind(st);
	budgetChartSyncPills(win, kind);
	var paper = budgetChartPaper(g);
	if (!paper) { return; }
	var model = st.chartModel;
	if (!model) { budgetChartEmpty(paper.ctx, paper.wide, paper.tall, budgetChartInk(), jawnosT('No activity in this period.')); return; }
	if (kind === 'spending') { budgetChartPaintSpending(paper, model, st, budgetChartInk()); return; }
	if (kind === 'net') { budgetChartPaintNet(paper, model, st, budgetChartInk()); return; }
	budgetChartPaintBalances(paper, model, st, budgetChartInk());
}

function budgetChartPaintBalances(paper, model, st, ink) {
	var ctx = paper.ctx, wide = paper.wide, tall = paper.tall;
	if (!model.stops.length || !model.hasBalances) { budgetChartEmpty(ctx, wide, tall, ink, jawnosT('No account activity in this period.')); return; }
	var pad = budgetChartPad;
	var plotW = Math.max(10, wide - pad.left - pad.right);
	var plotH = Math.max(10, tall - pad.top - pad.bottom);
	var low = model.low, high = model.high;
	if (low > 0) { low = 0; }
	if (high < low) { high = low + 1; }
	if (high === low) { high = low + 1; }
	var range = high - low;
	var yOf = function(value) { return pad.top + plotH - ((value - low) / range) * plotH; };
	var xOf = function(index) { return pad.left + (plotW * (index + 0.5)) / model.increments; };
	var step = plotW / model.increments;
	if (st.hover >= 0 && st.hover < model.increments) {
		ctx.save();
		ctx.fillStyle = ink.accent;
		ctx.globalAlpha = 0.07;
		ctx.fillRect(pad.left + step * st.hover, pad.top, step, plotH);
		ctx.restore();
	}
	budgetChartDrawTimeFrame(ctx, wide, tall, ink, model, low, high, yOf, xOf);
	ctx.save();
	ctx.beginPath();
	$.each(model.totals, function(i, value) {
		if (i === 0) { ctx.moveTo(xOf(i), yOf(value)); }
		else { ctx.lineTo(xOf(i), yOf(value)); }
	});
	ctx.lineTo(xOf(model.increments - 1), pad.top + plotH);
	ctx.lineTo(xOf(0), pad.top + plotH);
	ctx.closePath();
	ctx.fillStyle = ink.accent;
	ctx.globalAlpha = 0.10;
	ctx.fill();
	ctx.restore();
	ctx.lineJoin = 'round';
	ctx.lineCap = 'round';
	var draw = function(points, colour, width, alpha) {
		if (!points.length) { return; }
		ctx.save();
		ctx.globalAlpha = alpha || 1;
		ctx.strokeStyle = colour || ink.muted;
		ctx.lineWidth = width;
		ctx.beginPath();
		$.each(points, function(i, value) {
			if (i === 0) { ctx.moveTo(xOf(i), yOf(value)); }
			else { ctx.lineTo(xOf(i), yOf(value)); }
		});
		ctx.stroke();
		ctx.restore();
	};
	$.each(model.series, function(i, row) {
		if (row.account.graphable == 'no') { return; }
		var colour = (row.account.settings && row.account.settings.colour) ? row.account.settings.colour : ink.muted;
		draw(row.points, colour, 1.1, 0.55);
	});
	draw(model.totals, ink.accent, 2.2, 1);
	if (st.hover >= 0 && st.hover < model.increments) {
		ctx.save();
		ctx.fillStyle = ink.accent;
		ctx.beginPath();
		ctx.arc(xOf(st.hover), yOf(model.totals[st.hover]), 3, 0, Math.PI * 2);
		ctx.fill();
		ctx.restore();
	}
}

function budgetChartPaintNet(paper, model, st, ink) {
	var ctx = paper.ctx, wide = paper.wide, tall = paper.tall;
	if (!model.stops.length || !model.hasNet) { budgetChartEmpty(ctx, wide, tall, ink, jawnosT('No income or spending in this period.')); return; }
	var pad = budgetChartPad;
	var plotW = Math.max(10, wide - pad.left - pad.right);
	var plotH = Math.max(10, tall - pad.top - pad.bottom);
	var low = Math.min(0, model.netLow);
	var high = Math.max(0, model.netHigh);
	if (high <= low) { high = low + 1; }
	var range = high - low;
	var yOf = function(value) { return pad.top + plotH - ((value - low) / range) * plotH; };
	var xOf = function(index) { return pad.left + (plotW * (index + 0.5)) / model.increments; };
	var step = plotW / model.increments;
	if (st.hover >= 0 && st.hover < model.increments) {
		ctx.save();
		ctx.fillStyle = ink.accent;
		ctx.globalAlpha = 0.07;
		ctx.fillRect(pad.left + step * st.hover, pad.top, step, plotH);
		ctx.restore();
	}
	budgetChartDrawTimeFrame(ctx, wide, tall, ink, model, low, high, yOf, xOf);
	var zeroY = yOf(0);
	var width = Math.max(2, Math.min(26, step * 0.56));
	$.each(model.stops, function(i, stop) {
		var value = stop.net || 0;
		if (!value) { return; }
		var top = value >= 0 ? yOf(value) : zeroY;
		var height = Math.max(1, Math.abs(yOf(value) - zeroY));
		ctx.save();
		ctx.globalAlpha = 0.78;
		ctx.fillStyle = value >= 0 ? ink.good : ink.bad;
		ctx.fillRect(xOf(i) - width / 2, top, width, height);
		ctx.restore();
	});
}

function budgetChartFitText(ctx, text, maxWidth) {
	if (ctx.measureText(text).width <= maxWidth) { return text; }
	var out = text;
	while (out.length > 1 && ctx.measureText(out + '...').width > maxWidth) { out = out.slice(0, -1); }
	return out + '...';
}

function budgetChartPaintSpending(paper, model, st, ink) {
	var ctx = paper.ctx, wide = paper.wide, tall = paper.tall;
	if (!model || !model.hasSpending) { budgetChartEmpty(ctx, wide, tall, ink, jawnosT('No spending in this period.')); return; }
	var rows = model.spending;
	var count = rows.length;
	var left = 8, right = 8, top = 10, bottom = 10;
	var rowH = Math.max(18, (tall - top - bottom) / count);
	var labelW = Math.min(170, Math.max(76, wide * 0.28));
	var valueW = Math.min(110, Math.max(64, wide * 0.18));
	var barLeft = left + labelW + 10;
	var barRight = wide - right - valueW;
	var plotW = Math.max(20, barRight - barLeft);
	var max = rows[0].amount || 1;
	var barH = Math.max(8, Math.min(18, rowH * 0.56));
	ctx.font = '500 12px ' + ink.font;
	ctx.textBaseline = 'middle';
	$.each(rows, function(i, row) {
		var y = top + rowH * (i + 0.5);
		if (st.hover === i) {
			ctx.save();
			ctx.fillStyle = ink.accent;
			ctx.globalAlpha = 0.08;
			ctx.fillRect(0, y - rowH / 2, wide, rowH);
			ctx.restore();
		}
		ctx.fillStyle = ink.ink;
		ctx.textAlign = 'left';
		var shown = row.other ? row.app : format_name(row.app || '');
		var label = budgetChartFitText(ctx, shown, labelW);
		ctx.fillText(label, left, y);
		ctx.save();
		ctx.fillStyle = ink.line;
		ctx.globalAlpha = 0.45;
		ctx.fillRect(barLeft, y - barH / 2, plotW, barH);
		ctx.restore();
		var fillW = Math.max(1, plotW * (row.amount / max));
		ctx.save();
		ctx.fillStyle = row.other ? ink.muted : ink.accent;
		ctx.globalAlpha = 0.82;
		ctx.fillRect(barLeft, y - barH / 2, fillW, barH);
		ctx.restore();
		ctx.fillStyle = ink.ink;
		ctx.font = '600 12px ' + ink.font;
		ctx.textAlign = 'right';
		ctx.fillText(budgetMoneyFull(row.amount), wide - right, y);
		ctx.font = '500 12px ' + ink.font;
	});
}

function budgetChartLegend(win, st) {
	var box = budgetSelect(win, '#budget_chart_legend');
	var kind = budgetChartKind(st);
	var hint = budgetSelect(win, '.budget_chart_hint');
	if (hint.length) {
		hint.text(kind === 'spending' ? jawnosT('Hover a bar for its total.') : jawnosT('Hover a point for its figures; click it to show that period.'));
	}
	if (!box.length) { return; }
	var model = st.chartModel;
	if (!model) { box.html(''); return; }
	var ink = budgetChartInk();
	var html = '';
	if (kind === 'balances') {
		if (model.hasBalances) {
			html += '<span class="budget_legend_item"><span class="budget_tip_swatch" style="background:' + ink.accent + '"></span>' + jawnosT('Total') + '</span>';
			$.each(model.series, function(i, row) {
				var colour = (row.account.settings && row.account.settings.colour) ? row.account.settings.colour : ink.muted;
				var off = row.account.graphable == 'no';
				html += '<button type="button" class="budget_legend_item budget_legend_toggle' + (off ? ' budget_legend_off' : '') + '" data-account="' + budgetChartAttr(row.name) + '" aria-pressed="' + (off ? 'false' : 'true') + '">' +
					'<span class="budget_tip_swatch" style="background:' + budgetChartAttr(colour) + '"></span>' +
					budgetTipEscape(format_name(row.name)) + '</button>';
			});
		}
	}
	else if (kind === 'net') {
		var gain = 0, loss = 0;
		$.each(model.stops, function(i, stop) { gain += stop.in || 0; loss += stop.out || 0; });
		if (model.hasNet) {
			html += '<span class="budget_legend_item"><span class="budget_tip_swatch" style="background:' + ink.good + '"></span>' + jawnosT('Gain') + ' <b>' + budgetMoneyFull(gain) + '</b></span>';
			html += '<span class="budget_legend_item"><span class="budget_tip_swatch" style="background:' + ink.bad + '"></span>' + jawnosT('Loss') + ' <b>' + budgetMoneyFull(Math.abs(loss)) + '</b></span>';
			html += '<span class="budget_legend_item"><b>' + jawnosT('Net') + ' ' + budgetMoneyFull(gain + loss) + '</b></span>';
			html += '<span class="budget_legend_item budget_legend_note">' + jawnosT('Transfers excluded') + '</span>';
		}
	}
	else if (kind === 'spending') {
		if (model.hasSpending) {
			html += '<span class="budget_legend_item">' + jawnosT('Spent') + ' <b>' + budgetMoneyFull(model.spendingTotal) + '</b></span>';
		}
	}
	box.html(html);
}

// An account name is the person's own text, and the tooltip is built as an HTML
// string: escape the name before it joins that string, and keep the money
// formatting untouched.
function budgetTipEscape(value) {
	return $('<div>').text(value == null ? '' : String(value)).html();
}

function budgetStopTip(st, index) {
	var stop = st.timeStops[index];
	var response = st.chartResponse || {};
	var span = (numeral(response.end).value() || 0) - (numeral(response.start).value() || 0);
	var html = '<div class="budget_tip_when">' + budgetChartLabel(stop.start, span) + '</div>';
	var minimum = 0;
	$.each(stop.series || {}, function(name, value) {
		var account = (response.accounts || {})[name] || {};
		minimum += numeral(account.settings && account.settings.minimum).value() || 0;
		if (account.graphable == 'no') { return; }
		var colour = (account.settings && account.settings.colour) ? account.settings.colour : '';
		html += '<div class="budget_tip_row"><span class="budget_tip_swatch" style="background:' + colour + '"></span>' +
			budgetTipEscape(format_name(name)) + '<b>' + budgetMoneyFull(value) + '</b></div>';
	});
	html += '<div class="budget_tip_row">' + format_name('available') + '<b>' + budgetMoneyFull((numeral(stop.total).value() || 0) - minimum) + '</b></div>';
	html += '<div class="budget_tip_row budget_tip_total">' + format_name('total') + '<b>' + budgetMoneyFull(stop.total) + '</b></div>';
	html += '<div class="budget_tip_hint">' + jawnosT('Click to open this period') + '</div>';
	return html;
}

function budgetNetTip(st, index) {
	var stop = st.timeStops[index];
	var response = st.chartResponse || {};
	var span = (numeral(response.end).value() || 0) - (numeral(response.start).value() || 0);
	var html = '<div class="budget_tip_when">' + budgetChartLabel(stop.start, span) + '</div>';
	html += '<div class="budget_tip_row"><span class="budget_tip_swatch" style="background:' + budgetChartInk().good + '"></span>' + jawnosT('In') + '<b>' + budgetMoneyFull(stop.in || 0) + '</b></div>';
	html += '<div class="budget_tip_row"><span class="budget_tip_swatch" style="background:' + budgetChartInk().bad + '"></span>' + jawnosT('Out') + '<b>' + budgetMoneyFull(stop.out || 0) + '</b></div>';
	var net = stop.net || 0;
	html += '<div class="budget_tip_row budget_tip_total"><b>' + jawnosT('Net') + ' ' + budgetMoneyFull(net) + '</b></div>';
	html += '<div class="budget_tip_hint">' + jawnosT('Click to open this period') + '</div>';
	return html;
}

function budgetSpendingTip(st, index) {
	var model = st.chartModel || {};
	var row = (model.spending || [])[index];
	if (!row) { return ''; }
	var share = model.spendingTotal > 0 ? Math.round((row.amount / model.spendingTotal) * 1000) / 10 : 0;
	var name = row.other ? row.app : format_name(row.app);
	var html = '<div class="budget_tip_when">' + budgetTipEscape(name) + '</div>';
	html += '<div class="budget_tip_row">' + jawnosT('Spent') + '<b>' + budgetMoneyFull(row.amount) + '</b></div>';
	html += '<div class="budget_tip_row">' + jawnosT('Share') + '<b>' + share + '%</b></div>';
	return html;
}

function budgetSpendingIndex(canvas, event, count) {
	var point = budgetChartPointer(canvas, event);
	var tall = Math.round(numeral($(canvas).css('height')).value()) || 0;
	var top = 10, bottom = 10;
	var plotH = Math.max(10, tall - top - bottom);
	var index = Math.floor(((point.y - top) / plotH) * count);
	if (index < 0) { index = 0; }
	if (index >= count) { index = count - 1; }
	return { index: index, point: point };
}

$(document).on('mousemove touchmove', '#budget_account_canvas', function(event) {
	var w = budgetWindowFor(this);
	var st = budgetState(w);
	if (!st || !st.chartModel) { return; }
	var kind = budgetChartKind(st);
	var model = st.chartModel;
	var hit;
	if (kind === 'spending') {
		if (!model.hasSpending) { return; }
		hit = budgetSpendingIndex(this, event, model.spending.length);
	}
	else {
		if (!model.increments) { return; }
		if (kind === 'net' && !model.hasNet) { return; }
		if (kind !== 'net' && !model.hasBalances) { return; }
		hit = budgetChartIndex(this, event, model.increments);
	}
	if (hit.index === st.hover) { return; }
	st.hover = hit.index;
	budgetChartPaint(w);
	var html = kind === 'spending' ? budgetSpendingTip(st, hit.index) : (kind === 'net' ? budgetNetTip(st, hit.index) : budgetStopTip(st, hit.index));
	budgetTipShow(w, '#budget_account_information', html, hit.point);
});

$(document).on('mouseleave', '#budget_account_canvas', function() {
	var w = budgetWindowFor(this);
	var st = budgetState(w);
	if (st && st.hover !== -1) {
		st.hover = -1;
		budgetChartPaint(w);
	}
	budgetSelect(w, '#budget_account_information').hide();
});

// A click on a time chart names a period: the chart is redrawn for the stop
// under the pointer, which is the period the hover was only describing.
$(document).on('click', '#budget_account_canvas', function(event) {
	var w = budgetWindowFor(this);
	var st = budgetState(w);
	if (!st || !st.chartModel) { return; }
	budgetSelect(w, '#budget_account_information').hide();
	if (budgetChartKind(st) === 'spending') { return; }
	if (!st.timeStops.length) { return; }
	var hit = budgetChartIndex(this, event, st.timeStops.length);
	var stop = st.timeStops[hit.index];
	if (!stop) { return; }
	budgetInit({ period: { start: Math.round(stop.start), end: Math.round(stop.end) } });
});

$(document).on('click', '.budget_chart_pill', function() {
	var kind = $(this).attr('data-budget-chart');
	if (!kind) { return; }
	var w = budgetWindowFor(this);
	var st = budgetState(w);
	if (!st || st.chartKind === kind) { return; }
	st.chartKind = kind;
	st.hover = -1;
	budgetSelect(w, '#budget_account_information').hide();
	budgetChartSyncPills(w, kind);
	if (st.chartResponse) { budgetAccountCanvasWriter(st.chartResponse, w); }
});

$(document).on('click', '.budget_account, .budget_legend_toggle', function(event) {
	event.preventDefault();
	var name = $(this).attr('account');
	if (!name) { name = $(this).attr('data-account'); }
	if (!name || name === 'total') { return; }
	budgetChartToggleAccount(budgetWindowFor(this), name);
});

$(document).on('click', '#budget_settings_toggle', function() {
	var bs = $('#budget_settings');
	var visible = bs.is(':visible');
	if ( visible ) {
		bs.hide();
	}
	else {
		bs.show();
	}
});

$(document).on('change', '.budget_config', function() {
	clearTimeout(budgetConfigTimeout);
	var setting = $(this).val();
	var wait_time = 1000;
	var config = $(this).attr('config');
	if ($(this).attr('multiple') == "multiple") {
		setting = JSON.stringify(setting);
	}
	var delorean = deloreanBringer();
	delorean[config] = setting;
	var new_settings = {};
	$('#budget_display').val('');
	if ($(this).attr('id') != 'budget_display') {
		var display = $('#budget_display').attr('budget_display');
		display = display + '_display';
		new_settings[display] = '';
	}

	new_settings[config] = setting;
	if (config == 'scope') {
		new_settings['start_time'] = '';
		new_settings['end_time'] = '';
		wait_time += 200;
	}
	budgetInit({ 'new_settings': new_settings });

});

$(document).on('change', '.budget_time', function() {
	var setting = $(this).attr('setting');


	var value = $('.budget_time[setting="' + setting + '"]').val();
//	settingSetter({ 'app': 'budget', 'setting': setting, 'value': value });
	var new_settings = {};
	new_settings[setting] = value;	

	budgetInit({ 'new_settings': new_settings });


});


$(document).on('click', '.budget_row', function() {
	var row = $(this);
	var app = row.attr('app');
	var movement = row.attr('movement');
	var status = row.attr('status');
	var rows = $('.budget_detail_row[movement="' + movement + '"][app="' + app + '"]');
	if (status == 'closed') {
		rows.show();
		row.attr('status','open');
	}
	else {
		rows.hide();
		row.attr('status','closed');
	}
});

$(document).on('click', '.budget_app', function() {
	var dr = $(this).closest('.budget_detail_row');
	var timestamp = dr.attr('timestamp');
	var server_time = dr.attr('server_time');
	var app = $(this).attr('app');
	var filter = dr.attr('filter');
	var sorts = localStorage.getItem('sorts');
	var scope = localStorage.getItem('scope');
	appointmentGrabber(app,timestamp);
	var variables = { app: app, filter: filter, sorts: sorts, timeshift: '0d', time_machine: '', timestamp: timestamp, scope: scope };
	var budgetAppAttempts = 0;
	var budgetAppInterval = setInterval(function() {
		budgetAppAttempts++;
		// give up after 10s if the window never appears, so we don't poll forever
		if (budgetAppAttempts > 50) { clearInterval(budgetAppInterval); return; }
		var parent = $('.wind[app="' + app + '"]');
		if (parent.length > 0) {
			var container = parent.find('.re_details');
		
			$.ajax({ 
				url: '/manager/appointment_details',
				type: 'GET',
				data: variables,
				success: function(response) {
					clearInterval(budgetAppInterval);
					container.html(response);
					container.show();
					appointment_chron();
				}
			});
		}
	},200);
});

$(document).on('click', '.budget_invoice', function() {
	var row = $(this);
	var app = row.attr('app');
	var uuid = row.attr('uuid');
	var timestamp = row.attr('timestamp');
	var sorts = localStorage.getItem('sorts');
	var scope = localStorage.getItem('scope');
	appointmentGrabber(app,timestamp);
	var variables = { app: app, uuid: uuid, sorts: sorts, timeshift: '0d', time_machine: '', timestamp: timestamp, scope: scope };
	var budgetInvoiceAttempts = 0;
	var budgetInvoiceInterval = setInterval(function() {
		budgetInvoiceAttempts++;
		// give up after 10s if the window never appears, so we don't poll forever
		if (budgetInvoiceAttempts > 50) { clearInterval(budgetInvoiceInterval); return; }
		var parent = $('.wind[app="' + app + '"]');
		if (parent.length > 0) {
			var container = parent.find('.re_details');
			if (container.length == 0) { return; }
			clearInterval(budgetInvoiceInterval);
			$.ajax({
				url: '/manager/appointment_details',
				type: 'GET',
				data: variables,
				success: function(response) {
					container.html(response);
					container.show();
					appointment_chron();
				}
			});
		}
	},200);
});

$(document).on('click', '.budget_invoice_payments_toggle', function(e) {
	e.stopPropagation();
	var uuid = $(this).attr('uuid');
	$('.budget_invoice_payment_row[uuid="' + uuid + '"]').toggle();
});

$(document).on('click', '.budget_autocalc', function() {
	var button = $(this);
	var app = button.attr('app');
	var circumstance = $(this).attr('circumstance');
	var timestamp = Date.now();
	button.addClass('active');
	var autoCalcInterval;
	var autoCalcTimeout;
	button.addClass('medium_thumb').removeClass('little_thumb');
	autoCalcInterval = setInterval(function() {
		button.addClass('little_thumb').removeClass('medium_thumb');
		clearTimeout(autoCalcTimeout);
		autoCalcTimeout = setTimeout(function() {
			button.addClass('medium_thumb').removeClass('little_thumb');
		},500);
	}, 1000);

	$.ajax({
		url: '/manager/budget/autocalc',
		type: 'GET',
		data: { timestamp: timestamp, app: app, circumstance: circumstance },
		success: function(response) {
			button.addClass('medium_thumb').removeClass('little_thumb');
			clearInterval(autoCalcInterval);

		//	if ($('.wind[app="budget"').is(':visible')) {
				var message = 'These are the autocalcs for ' + response.data.formatted_app + '<br><br>';
				$.each(response, function(i,v) {
					if (i != 'data') {
						message += '<button app="' + response.data.app + '" circumstance="' + response.data.circumstance + '" result="' + v.formatted_result + '" class="budget_autocalc_accept">' + v.formatted_result +'</button><br>';
					}
				});
				message += '<br>';
				jawnosAlert(message);
				$(this).removeClass('active');
		//	}
			if ($('.wind[app="' + app + '"]').is(':visible')) {
				inventoryDetails(app);
			}
		},
		error: function() {
			// stop the pulse if the autocalc request failed
			button.addClass('medium_thumb').removeClass('little_thumb');
			clearInterval(autoCalcInterval);
		}
	});
});

// the autocalc popover's older buttons carry only the whole entry; read it back
// into the parts the row editor wants
function budgetSuggestionParts(circumstance, entry) {
	entry = $.trim(entry || '');
	var direction = 'floor';
	if (entry.indexOf('<=') === 0) { direction = 'ceiling'; entry = entry.slice(2); }
	else if (entry.indexOf('>=') === 0) { entry = entry.slice(2); }
	var scope = '';
	var slash = entry.lastIndexOf('/');
	if (slash > -1) { scope = entry.slice(slash + 1); entry = entry.slice(0, slash); }
	// the autocalc names a total's scope by its symbol; the budget wants the unit
	var units = { s: 'second', m: 'minute', h: 'hour', d: 'day', w: 'week', M: 'month', y: 'year' };
	if (units[scope]) { scope = units[scope]; }
	var measure = (circumstance === 'occurences') ? '' : ((circumstance === 'total') ? '$' : circumstance);
	var amount = entry;
	if (measure === '$') { amount = amount.replace(/^\$/, ''); }
	else if (measure !== '' && measure !== 'duration' && amount.slice(-measure.length) === measure) {
		amount = amount.slice(0, -measure.length);
	}
	return { amount: amount, measure: measure, scope: scope, direction: direction };
}

// Set the budget the panel recommends: the entry keeps its scope and direction,
// the entry it replaces is named exactly, and the forms on screen (the Budget
// app's table and Configure's row editor) show the new value.
$(document).on('click', '.budget_autocalc_accept', function() {
	var button = $(this);
	var app = button.attr('app');
	var circumstance = button.attr('circumstance');
	var b = $('.budget_edit_input[app="' + app + '"][circumstance="' + circumstance + '"]');
	var amount, measure, scope, direction, previous, result;
	if (typeof button.attr('amount') === 'undefined') {
		var parts = budgetSuggestionParts(circumstance, button.attr('result'));
		amount = parts.amount;
		measure = parts.measure;
		scope = parts.scope;
		direction = parts.direction;
		previous = b.length ? (b.attr('value') || '') : '';
		result = budgetGoalsEntry(amount, measure, scope, direction);
	}
	else {
		amount = button.attr('amount');
		measure = button.attr('measure') || '';
		scope = button.attr('scope') || '';
		direction = button.attr('direction') || 'floor';
		previous = button.attr('previous') || '';
		result = budgetGoalsEntry(amount, measure, scope, direction);
	}
	b.val(result);
	b.attr('value', result);
	var form = $('.budget_goals[app="' + app + '"][setting="budget"]');
	if (form.length) {
		budgetGoalsRowSet(form, measure, amount, scope, direction);
		var label = $('.app_configure_toggle[setting="budget"][app="' + app + '"]');
		if (label.length) {
			label.find('.ability_label').html('<b>' + label.attr('formatted_setting') + ':</b> ' + budgetGoalsValue(form).slice(0, 20));
		}
	}
	jawnosAlertClose();
	$.ajax({
		url: '/manager/budget/edit',
		type: 'POST',
		data: { app: app, value: result, previous: previous, circumstance: circumstance },
		success: function(response) {
			if ($('.wind[app="' + app + '"]').is(':visible')) {
				inventoryDetails(app);
			}
		}
	});
});



$(document).on('change, focusout', '.budget_edit_input', function() {
	var input = $(this);
	var app = input.attr('app');
	var value = input.val();
	var circumstance = input.attr('circumstance');
	var previous = input.attr('value') || '';
	// change and focusout both fire on a blur; only one of them is a real edit
	if (value === previous) { return; }
	input.attr('value', value);
	var timestamp = Date.now();
	$.ajax({
		url: '/manager/budget/edit',
		type: 'POST',
		data: { app: app, value: value, previous: previous, circumstance: circumstance },
		success: function(response) {
		}
	});
});


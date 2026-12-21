var statistic_hour_labels = ['12a','1a','2a','3a','4a','5a','6a','7a','8a','9a','10a','11a','12p','1p','2p','3p','4p','5p','6p','7p','8p','9p','10p','11p'];

// The wheel's colours are the panel's own: manager.css defines one set for the
// light theme and one for body.dark_theme, so the slices, their legend and the
// status cells stay in step and a theme change cannot leave half the panel on
// the other palette.
var inventory_palette_fallback = ['#3d6fa8','#b8792f','#5b8f61','#83639e','#b26a74','#3f8484','#8a8a4f','#6b7a8a'];

function inventoryCssValue(container, name, fallback) {
	var node = container ? (container.nodeType === 1 ? container : $(container)[0]) : null;
	var styles = (node && window.getComputedStyle) ? window.getComputedStyle(node) : null;
	var value = styles ? (styles.getPropertyValue(name) || '').trim() : '';
	return value || fallback;
}

function inventoryPalette(container) {
	var out = [];
	for (var i = 1; i <= inventory_palette_fallback.length; i++) {
		out.push(inventoryCssValue(container, '--inv-color-' + i, inventory_palette_fallback[i - 1]));
	}
	return out;
}

function inventoryHex(color) {
	var m = /^#([0-9a-f]{6})$/i.exec(color || '');
	if (!m) { return null; }
	return [parseInt(m[1].substr(0, 2), 16), parseInt(m[1].substr(2, 2), 16), parseInt(m[1].substr(4, 2), 16)];
}

// A wheel with more slices than the palette has hues borrows them again a step
// toward the panel's own ink, so two slices never land on the identical colour.
function inventorySliceColour(palette, ink, index) {
	var base = palette[index % palette.length];
	var cycle = Math.floor(index / palette.length);
	if (!cycle) { return base; }
	var a = inventoryHex(base), b = inventoryHex(ink);
	if (!a || !b) { return base; }
	var t = Math.min(.4, .14 * cycle);
	var mix = [0, 1, 2].map(function(k) { return Math.round(a[k] + (b[k] - a[k]) * t); });
	return '#' + mix.map(function(v) { return ('0' + v.toString(16)).slice(-2); }).join('');
}

// Whole-number percentages that add up to 100: floor every share, then hand the
// points left over to the largest fractions.
function inventoryShares(list) {
	var total = 0;
	list.forEach(function(p) { total += p.value; });
	if (!(total > 0)) { return []; }
	var out = [];
	var used = 0;
	list.forEach(function(p, i) {
		var exact = 100 * p.value / total;
		var percent = Math.floor(exact + 1e-9);
		used += percent;
		out.push({ label: p.label, value: p.value, percent: percent, remainder: exact - percent, order: i });
	});
	var left = 100 - used;
	out.slice().sort(function(a, b) { return b.remainder - a.remainder || a.order - b.order; }).forEach(function(p) {
		if (left > 0) { p.percent++; left--; }
	});
	return out;
}

// The scope the wheel is a share of. The allocation view's units are clock
// components rather than scopes, so the day is the one that still reads as a
// scope there; a scope that is simply empty still answers for itself and gets
// the empty wheel rather than a different one.
function inventoryAllocationScope(data, unit) {
	var all = data.allocation || {};
	if (all[unit]) { return unit; }
	if (all.day) { return 'day'; }
	for (var k in all) { if (all.hasOwnProperty(k)) { return k; } }
	return '';
}

// "<label> <percent>%", written the way the interface language writes it.
function inventoryShareLine(p) {
	var fallback = p.label + ' ' + p.percent + '%';
	if (typeof jawnosT !== 'function') { return fallback; }
	var template = jawnosT('inventory.share_line');
	if (!template || template.indexOf('{1}') < 0) { return fallback; }
	return jawnosT('inventory.share_line', p.label, p.percent);
}

function inventoryPieEmpty(ctx, g, wide, tall, quiet, font) {
	var text = g.getAttribute('data-empty') || 'No time recorded';
	if (typeof jawnosT === 'function') { text = jawnosT(text); }
	var rad = Math.max(8, Math.min(tall, wide * .45) / 2 - 8);
	var cx = wide / 2;
	var cy = tall / 2;
	ctx.save();
	ctx.beginPath();
	ctx.arc(cx, cy, rad, 0, Math.PI * 2);
	ctx.setLineDash([4, 4]);
	ctx.lineWidth = 1.5;
	ctx.strokeStyle = quiet;
	ctx.stroke();
	ctx.setLineDash([]);
	ctx.font = '400 11px ' + (font || 'system-ui, Arial');
	ctx.fillStyle = quiet;
	ctx.textAlign = 'center';
	ctx.textBaseline = 'middle';
	ctx.fillText(text, cx, cy);
	ctx.restore();
}

// The slices of the share wheel, in the order they were drawn: the scope on
// screen split into its own parts, or the two older clocks.
function statisticPieSlices(data, unit, mode) {
	var slices = [];
	if (mode == 'hour') {
		var hp = data.hour_profile || [];
		slices = inventoryShares(statistic_hour_labels.map(function(label, h) {
			return { label: label, value: numeral(hp[h]).value() || 0 };
		}));
	}
	else if (mode == 'weekday') {
		var wp = data.weekday_profile || [];
		var names = ['Sun','Mon','Tue','Wed','Thu','Fri','Sat'];
		slices = inventoryShares(names.map(function(label, d) {
			return { label: label, value: numeral(wp[d]).value() || 0 };
		}));
	}
	else {
		var scope = inventoryAllocationScope(data, unit);
		var alloc = scope ? (data.allocation || {})[scope] : null;
		slices = (alloc && alloc.slices) ? alloc.slices.filter(function(p) {
			return p.value > 0;
		}).map(function(p) {
			return { label: p.label, value: p.value, percent: p.percent };
		}) : [];
	}
	return slices;
}

function statisticPie(data, unit, mode) {
	var g = document.getElementById(data.app + '_pie_graph');
	if (!g || !g.getContext) { return; }
	g.statistic_pie_data = data;
	g.statistic_pie_unit = unit;
	g.statistic_pie_mode = mode;
	g.statistic_pie_hover = -1;
	statisticPiePaint(g);
	jawnosCanvasResizeWatch(g, function() { statisticPie(data, unit, mode); });
}

function statisticPiePaint(g) {
	var data = g.statistic_pie_data;
	if (!data) { return; }
	var unit = g.statistic_pie_unit;
	var mode = g.statistic_pie_mode || 'scope';
	var hover = (typeof g.statistic_pie_hover === 'number') ? g.statistic_pie_hover : -1;
	var paper = inventoryCanvasPaper(g);
	if (!paper) { return; }
	var ctx = paper.ctx, wide = paper.wide, tall = paper.tall;

	var wrap = $(g).closest('.inventory_details');
	var container = wrap.length ? wrap[0] : inventoryCanvasContainer(g);
	var palette = inventoryPalette(container);
	var themeInk = inventoryChartInk(container);
	var ink = inventoryCssValue(container, '--inv-ink', themeInk.ink);
	var quiet = inventoryCssValue(container, '--inv-quiet-ink', themeInk.muted);
	var edge = inventoryCssValue(container, '--inv-slice-edge', themeInk.panel);
	var font = themeInk.font || 'system-ui, Arial';
	var slices = statisticPieSlices(data, unit, mode);
	if (!slices.length) {
		g.statistic_pie_model = { mode: mode, slices: [], cx: 0, cy: 0, rad: 0 };
		g.statistic_pie_slices = [];
		inventoryPieEmpty(ctx, g, wide, tall, quiet, font);
		return;
	}

	// The legend runs in time order, in as many columns as the panel is wide,
	// balanced to the number of slices the wheel carries and centred with the
	// wheel, so a handful of hours fills the card instead of hanging off its left.
	var line = 14;
	var rad = Math.max(8, Math.min(tall, wide * .45) / 2 - 8);
	var cy = tall / 2;
	ctx.font = '500 10px ' + font;
	var widest = 0;
	slices.forEach(function(p) {
		widest = Math.max(widest, ctx.measureText(inventoryShareLine(p)).width + 22);
	});
	var column_width = Math.max(52, widest);
	var maxRows = Math.max(1, Math.floor((tall - 12) / line));
	var wheelLeft = 8;
	var cx0 = wheelLeft + rad;
	var legendLeft0 = cx0 + rad + 8;
	var room = Math.max(0, wide - legendLeft0 - 4);
	var columns = Math.max(1, Math.min(3, Math.floor(room / column_width)));
	var capacity = columns * maxRows;
	// The scope wheel is the one that folds: a busy hour has more minutes than
	// the legend has room for. The older by-hour and by-weekday wheels keep
	// every slice they were given, as they did before.
	var fold = (mode != 'hour' && mode != 'weekday');
	var shown = slices;
	if (fold && slices.length > capacity) {
		var other_label = g.getAttribute('data-other') || 'other';
		if (typeof jawnosT === 'function') { other_label = jawnosT(other_label); }
		var keep = Math.max(1, capacity - 1);
		var rest = { label: other_label, value: 0, percent: 0 };
		for (var i = keep; i < slices.length; i++) {
			rest.value += slices[i].value;
			rest.percent += slices[i].percent;
		}
		shown = slices.slice(0, keep).concat([rest]);
	}
	columns = Math.max(1, Math.min(columns, shown.length));
	var rows = Math.min(maxRows, Math.max(1, Math.ceil(shown.length / columns)));
	var groupW = (cx0 + rad + 8 + columns * column_width) - wheelLeft;
	var shift = Math.max(0, Math.round((wide - groupW) / 2));
	var cx = cx0 + shift;
	var lx = legendLeft0 + shift;
	var y0 = Math.max(14, Math.round((tall - rows * line) / 2 + 9));

	var total = 0;
	shown.forEach(function(p) { total += p.value; });
	var ang = -Math.PI / 2;
	var geometry = [];
	shown.forEach(function(p, i) {
		var a0 = (ang + Math.PI / 2) % (Math.PI * 2);
		if (a0 < 0) { a0 += Math.PI * 2; }
		var slice = total > 0 ? (p.value / total) * Math.PI * 2 : 0;
		var a1 = a0 + slice;
		if (i === shown.length - 1) { a1 = Math.PI * 2; }
		var on = (hover === i);
		var r = rad + (on ? 3 : 0);
		ctx.beginPath();
		ctx.moveTo(cx, cy);
		ctx.arc(cx, cy, r, ang, ang + slice);
		ctx.closePath();
		ctx.fillStyle = inventorySliceColour(palette, ink, i);
		ctx.fill();
		ctx.strokeStyle = edge;
		ctx.lineWidth = on ? 2 : 1;
		ctx.stroke();
		geometry.push({ index: i, label: p.label, value: p.value, percent: p.percent, start: a0, end: a1 });
		ang += slice;
	});

	ctx.textBaseline = 'alphabetic';
	shown.forEach(function(p, i) {
		var col = Math.floor(i / rows);
		var row = i % rows;
		var x = lx + col * column_width;
		var y = y0 + row * line;
		if (x + 20 > wide) { return; }
		ctx.globalAlpha = (hover < 0 || hover === i) ? 1 : .55;
		ctx.fillStyle = inventorySliceColour(palette, ink, i);
		ctx.fillRect(x, y - 8, 9, 9);
		ctx.fillStyle = ink;
		ctx.font = (hover === i ? '700 10px ' : '500 10px ') + font;
		ctx.fillText(inventoryShareLine(p), x + 13, y);
	});
	ctx.globalAlpha = 1;
	g.statistic_pie_model = { mode: mode, slices: geometry, cx: cx, cy: cy, rad: rad, total: total };
	g.statistic_pie_slices = geometry;
}

$(document).on('click', '.statistic_entry', function(e) {
	var s = $(this);
	// the reading in the cell turns on its own click; the rest of the cell is what
	// opens that period's panel
	if ($(e.target).closest('.jawnos_duration').length) { return; }
	var ir = s.closest('.appointment');
	var app = ir.attr('app');
	var timestamp = s.attr('timestamp');
	var scope = s.attr('scope');
	var zone = s.attr('zone');
	var mouse = mouse_position();
	var start_timestamp = s.attr('start_timestamp');
	var end_timestamp = s.attr('end_timestamp');
	$.ajax({
		url: '/manager/inventory/information',
		type: 'GET',
		data: { 
			app: app, 
			timestamp: s.attr('inventory_timestamp') || timestamp, 
			scope: scope,
			zone: zone,
			x: mouse['x'], 
			y: mouse['y'],
			start_timestamp: start_timestamp,
			end_timestamp: end_timestamp,
		},
		success: function(response) {
			var $html = $(response.html);
			var id = $html.attr('id');
			$('.statistic_information_container[app="' + app + '"]').append($html);
			var info = $('#' + id);
			if ((numeral(info.css('left')).value() + info.width()) > $(window).width()) {
				var new_left = ($(window).width() - info.width() - 5);
				info.css({'left': new_left + 'px'});
			}
			else if (numeral(info.css('left')).value() < 0) {
				info.css({'left': '5px'});
			}
			if ((numeral(info.css('top')).value() + info.height()) > $(window).height()) {
				var new_top = ($(window).height() - info.height() - 5);
				info.css({'top': new_top + 'px' });
			}
			statisticGrapher(response.details,id + '_canvas', numeral(start_timestamp).value());
			appointment_chron();
			// the reading of the period arrives separately: the model can be slow, so
			// the panel is drawn first and the summary fills in when it answers
			var summary = $html.find('.statistic_summary');
			$.ajax({
				url: '/manager/inventory/summary',
				type: 'GET',
				data: { app: app, scope: scope, zone: zone, timestamp: (s.attr('inventory_timestamp') || timestamp), start_timestamp: start_timestamp, end_timestamp: end_timestamp },
				success: function(r) {
					summary.text((r && r.summary) ? r.summary : '');
				},
				error: function() { summary.text(''); }
			});
		}
	});
});

$(document).on('click', '.close_statistic_info', function() {
	$(this).closest('.statistic_info').remove();
});

$(document).on('click', '.statistic_appointments', function() {
	var s = $(this);
	var ir = s.closest('.appointment');
	var app = ir.attr('app');
	var timestamp = s.attr('timestamp');
	var scope = s.attr('scope');
	var container = ir.find('.re_details');
	var sscv = ir.find('.statistic_scope_count').val();
	var sm = ir.find('.statistic_movement');
	var sdv = ir.find('.statistic_display').val();
	var sdl = ir.find('.statistic_lock').attr('locked');
	var smv = sm.val();
	var jsmv = JSON.stringify(smv);
	var sorts = localStorage.getItem('sorts');
	var variables = { app: app, filter: 'all', sorts: sorts, timeshift: '0d', time_machine: '', timestamp: timestamp, scope: scope };
	$.ajax({ 
		url: '/manager/appointment_details',
		type: 'GET',
		data: variables,
		success: function(response) {
			container.html(response);
			container.show();
			appointment_chron();
			$('.appointment_contents[app="' + app + '"]').scrollTop(0);
		}
	});
});


$(document).on('click', '.system_evaluation', function() {
	var b = $(this);
	evaluationStation(b);
});

// a report is a headline until it is asked to be more: a tap anywhere on the
// report's header frame - the words or the space around them - opens or folds
// the body beneath it, while a tap inside the open body is left to the body's
// own links
$(document).on('click', '.appointment_evaluation', function(e) {
	if ($(e.target).closest('.evaluation_body').length) { return; }
	$(this).find('.evaluation_body').first().toggle();
});

// an app the report named walks to that appointment like any other name
$(document).on('click', '.evaluation_app_link', function() {
	var link = $(this);
	appointmentGrabber(link.attr('app'), Date.now());
});

$(document).on('change', '.evaluation_cadence', function() {
	var pick = $(this);
	pick.prop('disabled', true);
	$.ajax({
		url: '/manager/inventory/evaluate/nightly',
		type: 'POST',
		data: { app: pick.attr('app'), cadence: pick.val() },
		success: function(response) {
			pick.prop('disabled', false);
			// the cadence that now exists is the truth: paint what the server says
			// rather than what was asked for
			if (response['cadence']) { pick.val(response['cadence']); }
		},
		error: function() {
			pick.prop('disabled', false);
		}
	});
});

$(document).on('change', '.nightly_evaluation_days', function() {
	var pick = $(this);
	var app = pick.attr('app');
	var nights = pick.val() || [];
	var all = $('.nightly_evaluation_days_all[app="' + app + '"]').first();
	// which days it runs (for daily and weekly); every day is All, and no day at
	// all stops the schedule rather than quietly falling back to every night
	all.prop('checked', nights.length === 0 || nights.length === 7);
	settingSetter({ app: app, setting: 'nightly_evaluation_days', value: nights.length ? nights.join(',') : 'none' });
});

$(document).on('change', '.nightly_evaluation_days_all', function() {
	var box = $(this);
	var app = box.attr('app');
	var pick = $('.nightly_evaluation_days[app="' + app + '"]').first();
	// All selects every day; clearing it clears the list and stops the schedule
	// until a day is picked
	if (box.is(':checked')) {
		pick.find('option').prop('selected', true);
		settingSetter({ app: app, setting: 'nightly_evaluation_days', value: '0,1,2,3,4,5,6' });
	}
	else {
		pick.find('option').prop('selected', false);
		settingSetter({ app: app, setting: 'nightly_evaluation_days', value: 'none' });
	}
});

$(document).on('change', '.evaluation_machine', function() {
	var pick = $(this);
	// which machine's queue runs the nights; the other machines follow at boot
	settingSetter({ app: pick.attr('app'), setting: 'evaluation_machine', value: pick.val() });
});

$(document).on('change', '.evaluation_depth', function() {
	var pick = $(this);
	// how much the next run writes: brief (a headline line) or full; the nightly
	// run reads the same setting
	settingSetter({ app: pick.attr('app'), setting: 'evaluation_depth', value: pick.val() });
});

function evaluationStation(b) {
	var timestamp = Date.now();
	var app = b.attr('app');
	var period = b.siblings('.evaluation_period').first().val() || '';
	var text = b.text();
	// the controls may sit in the strip, in the app's configuration, or in the
	// system settings - the report is looked for where the button is
	var zone = b.closest('.appointment_evaluation_zone');
	var report = zone.length ? zone.find('.appointment_evaluation').first() : $();
	if (report.length == 0) { report = b.siblings('.appointment_evaluation').first(); }
	if (report.length == 0) { report = b.parent().find('.appointment_evaluation').first(); }
	if (report.length == 0) { report = b.closest('.appointment').find('.appointment_evaluation').first(); }
	// the controls can live inside the report's accordion; a fresh report must
	// keep them, and a body the person already had open stays open
	var controls = report.find('.evaluation_controls_body').first();
	var was_open = report.find('.evaluation_body').first().is(':visible');
	b.text('* ' + text);
	report.text('The evaluator is reading the numbers...');
	clearInterval(configIntervals['sysEvaluateInterval']);
	clearTimeout(configIntervals['sysEvaluateTimeout']);
	configIntervals['sysEvaluateInterval'] = setInterval(function() {
		b.text('* * ' + text + ' * *');
		configIntervals['sysEvaluateTimeout'] = setTimeout(function() {
			b.text('* ' + text + ' *');
		},250);
	},500);
	$.ajax({
		url: '/manager/inventory/evaluate',
		type: 'POST',
		data: { timestamp: timestamp, app: app, period: period },
		success: function(response) {
			clearInterval(configIntervals['sysEvaluateInterval']);
			clearTimeout(configIntervals['sysEvaluateTimeout']);
			b.text(text);
			evaluationReportFill(report, response['evaluation_report'] || {}, response['pieces'], controls, was_open);
		},
		error: function() {
			clearInterval(configIntervals['sysEvaluateInterval']);
			clearTimeout(configIntervals['sysEvaluateTimeout']);
			b.text(text);
			evaluationReportFill(report, {}, { headline: 'The evaluation request failed.', chunks: [] }, controls, true);
		}
	});
}

// the model's report lands as text, and stays text - nothing in it may be
// taken for markup. The headline goes up, the chunks go behind it, and only
// the names the server matched come back as links.
function evaluationReportFill(container, r, pieces, controls, open) {
	pieces = pieces || {};
	controls = controls || $();
	container.empty();
var head = $('<b>').addClass('evaluation_headline hover').attr('hint', controls.length ? 'Tap to open the report and its controls' : 'Tap to open the whole report').text(pieces['headline'] || 'Evaluation');
var body = $('<div>').addClass('evaluation_body').css({ 'display':'none', 'white-space':'pre-wrap' });
$.each(pieces['chunks'] || [ { text: r['text'] || 'No report came back.' } ], function(i,chunk) {
	if (chunk['app']) {
		body.append($('<span>').addClass('evaluation_app_link hover').attr({ app: chunk['app'], hint: 'Open ' + chunk['text'] }).css('text-decoration', 'underline').text(chunk['text']));
	}
	else {
		body.append(document.createTextNode(chunk['text'] || ''));
	}
});
var linked = r['linked'] || {};
if (r['model'] || linked['construct']) {
	var foot = $('<i>').css('font-size', '80%');
	if (linked['app'] && linked['construct']) {
		foot.append($('<br>')).append(document.createTextNode('related to ')).append($('<span>').addClass('evaluation_app_link hover').attr({ app: linked['app'], hint: 'Open ' + linked['app'] }).css('text-decoration', 'underline').text(format_name(linked['app']))).append(document.createTextNode(' as ' + linked['construct']));
	}
	if (r['model']) {
		foot.append($('<br>')).append($('<span>').text(r['model']));
	}
	body.append(foot);
	}
	// the run/cadence controls travelled with the old report's body; put them
	// back inside the new one so the accordion is still the controls' home
	if (controls.length) { body.append(controls); }
	container.append(head).append(body);
	if (open) { body.show(); }
}

// The charts answer the mouse: a floating readout follows the pointer over a
// canvas, naming the row and column it is on, the window's own time (the row
// names alone say nothing about when a window is) and the value drawn there.
// A hovered period is marked on every drawing and a tap opens its window.
function inventoryTipPlace(info, x, y) {
	var gap = 16;
	var left = x + gap;
	var top = y + gap;
	var wide = info.outerWidth();
	var tall = info.outerHeight();
	if (left + wide > $(window).width() - 8) { left = x - wide - gap; }
	if (top + tall > $(window).height() - 8) { top = y - tall - gap; }
	if (left < 4) { left = 4; }
	if (top < 4) { top = 4; }
	info.css({ 'left': left + 'px', 'top': top + 'px' });
}

function inventoryTipPointer(m) {
	var original = m.originalEvent || m;
	var touch = (original.targetTouches && original.targetTouches.length) ? original.targetTouches[0] : original;
	return { x: touch.clientX, y: touch.clientY };
}

function inventoryTipLocal(g, point) {
	var rect = g.getBoundingClientRect();
	var thick = window.devicePixelRatio || 1;
	return {
		x: (point.x - rect.left) * ((g.width / thick) / (rect.width || 1)),
		y: (point.y - rect.top) * ((g.height / thick) / (rect.height || 1))
	};
}

function inventoryTipHtml(data, p, scope, display, node) {
	var html = '<div class="statistic_tip_title">' + inventoryEscape(inventoryPeriodName(p.ts)) + ' · ' + inventoryEscape(format_name(scope)) + '</div>';
	if (p.start) {
		html += '<div class="time" mode="fixed" timestamp="' + p.start + '"></div>';
	}
	if (p.end && p.end > p.start) {
		html += '<div class="time" mode="fixed" timestamp="' + (p.end - 1000) + '"></div>';
	}
	html += '<div class="statistic_tip_row"><span>' + inventoryEscape(format_name(display)) + '</span><b>' + inventoryEscape(inventoryFormatValue(data, p.raw, display)) + '</b></div>';
	if (p.cell && p.cell.occurences !== undefined && display != 'occurences') {
		html += '<div class="statistic_tip_row"><span>' + inventoryUiText('Occurrences') + '</span><b>' + inventoryEscape(numeral(p.cell.occurences).format('0,0')) + '</b></div>';
	}
	if (p.budget && p.budget.formatted_target) {
		html += '<div class="statistic_tip_row"><span>' + inventoryUiText('Target') + '</span><b>' + inventoryEscape(p.budget.formatted_target) + '</b></div>';
	}
	if (p.budget && p.budget.status) {
		var tone = inventoryTone(node, p.budget);
		var status = inventoryEscape(inventoryUiText(format_name(p.budget.status)));
		html += '<div class="statistic_tip_status">';
		if (tone && tone.bg && tone.ink) {
			html += '<span class="statistic_tip_chip" style="background-color:' + inventoryEscape(tone.bg) + ';color:' + inventoryEscape(tone.ink) + ';">' + status + '</span>';
		}
		else {
			html += '<span class="statistic_tip_chip">' + status + '</span>';
		}
		html += '</div>';
	}
	return html;
}

$(document).on('mousemove touchmove', '.statistic_graph', function(m) {
	var g = this;
	var model = g.statistic_model;
	var points = g.statistic_points;
	if (!model || !points || points.length == 0) { return; }
	var info = $(this).closest('.inventory_chart_wrap').find('.statistic_graph_information');
	if (info.length == 0) { return; }
	var point = inventoryTipPointer(m);
	var local = inventoryTipLocal(g, point);
	var hover = -1, best = Infinity;
	points.forEach(function(p) {
		if (p.value === null) { return; }
		var d = Math.abs(p.x - local.x);
		if (d < best) { best = d; hover = p.index; }
	});
	if (hover < 0) { info.hide(); return; }
	if (g.statistic_hover !== hover) {
		g.statistic_hover = hover;
		statisticLinePaint(g, g.statistic_line_mark, hover);
	}
	var p = model.series[hover];
	var key = p.ts + '_' + model.unit;
	if (info.attr('point') != key || info.attr('chart') != 'line') {
		info.html(inventoryTipHtml(g.statistic_line_data, p, model.unit, model.display, inventoryCanvasContainer(g))).attr({ point: key, chart: 'line' });
		appointment_chron();
	}
	info.show();
	inventoryTipPlace(info, point.x, point.y);
});

$(document).on('mousemove touchmove', '.statistic_bars', function(m) {
	var g = this;
	var data = g.statistic_bars_data;
	var bars = g.statistic_bars;
	if (!data || !bars || bars.length == 0) { return; }
	var info = $(this).closest('.inventory_chart_wrap').find('.statistic_graph_information');
	if (info.length == 0) { return; }
	var point = inventoryTipPointer(m);
	var local = inventoryTipLocal(g, point);
	var hover = -1;
	for (var i = 0; i < bars.length; i++) {
		if (!bars[i] || bars[i].value === null) { continue; }
		if (local.x >= bars[i].x - bars[i].half && local.x <= bars[i].x + bars[i].half) { hover = i; break; }
	}
	if (hover < 0) { info.hide(); return; }
	if (g.statistic_bars_hover !== hover) {
		g.statistic_bars_hover = hover;
		statisticBarsPaint(g, hover);
	}
	var p = g.statistic_bars_model.series[hover];
	var key = p.ts + '_' + g.statistic_bars_unit;
	if (info.attr('point') != key || info.attr('chart') != 'bars') {
		info.html(inventoryTipHtml(data, p, g.statistic_bars_unit, data.settings.s_display, inventoryCanvasContainer(g))).attr({ point: key, chart: 'bars' });
		appointment_chron();
	}
	info.show();
	inventoryTipPlace(info, point.x, point.y);
});

$(document).on('mousemove touchmove', '.statistic_pie', function(m) {
	var g = this;
	var data = g.statistic_pie_data;
	var model = g.statistic_pie_model;
	if (!data || !model || !model.slices || !model.slices.length) { return; }
	var info = $(this).closest('.inventory_chart_wrap').find('.statistic_graph_information');
	if (info.length == 0) { return; }
	var point = inventoryTipPointer(m);
	var local = inventoryTipLocal(g, point);
	var dx = local.x - model.cx, dy = local.y - model.cy;
	if (Math.sqrt(dx * dx + dy * dy) > model.rad + 4) {
		info.hide();
		if (g.statistic_pie_hover !== -1) { g.statistic_pie_hover = -1; statisticPiePaint(g); }
		return;
	}
	var ang = Math.atan2(dy, dx) + Math.PI / 2;
	if (ang < 0) { ang += Math.PI * 2; }
	var hover = -1;
	model.slices.forEach(function(s) {
		if (ang >= s.start && ang < s.end) { hover = s.index; }
	});
	if (hover < 0) { info.hide(); return; }
	if (g.statistic_pie_hover !== hover) {
		g.statistic_pie_hover = hover;
		statisticPiePaint(g);
	}
	var row = null;
	(g.statistic_pie_slices || []).forEach(function(s) { if (s.index === hover) { row = s; } });
	if (!row) { return; }
	var display = data.settings.s_display;
	var node = inventoryCanvasContainer(g);
	var detail = (model.mode == 'scope') ? inventoryFormatValue(data, row.value, display) : (numeral(row.value).format('0,0') + ' ' + inventoryUiText('Occurrences'));
	var key = model.mode + ':' + row.label;
	if (info.attr('point') != key || info.attr('chart') != 'pie') {
		var html = '<div class="statistic_tip_title">' + inventoryEscape(row.label) + '</div>';
		html += '<div class="statistic_tip_row"><span>' + inventoryUiText('Share') + '</span><b>' + row.percent + '%</b></div>';
		html += '<div class="statistic_tip_row"><span>' + inventoryEscape(format_name(display)) + '</span><b>' + inventoryEscape(detail) + '</b></div>';
		info.html(html).attr({ point: key, chart: 'pie' });
	}
	info.show();
	inventoryTipPlace(info, point.x, point.y);
});

$(document).on('mouseleave touchend touchcancel', '.statistic_graph, .statistic_bars, .statistic_pie', function() {
	var g = this;
	var wrap = $(this).closest('.inventory_chart_wrap');
	var info = wrap.find('.statistic_graph_information');
	info.hide().removeAttr('point');
	if (g.statistic_hover !== undefined && g.statistic_hover !== -1) {
		g.statistic_hover = -1;
		statisticLinePaint(g, g.statistic_line_mark, -1);
	}
	if (g.statistic_bars_hover !== undefined && g.statistic_bars_hover !== -1) {
		g.statistic_bars_hover = -1;
		statisticBarsPaint(g, -1);
	}
	if (g.statistic_pie_hover !== undefined && g.statistic_pie_hover !== -1) {
		g.statistic_pie_hover = -1;
		statisticPiePaint(g);
	}
});

// A tap on a point or a bar opens the period it names, the same panel a tap on
// the table cell opens; a swipe or a drag is left to the page walk.
var inventory_chart_down = null;
$(document).on('pointerdown touchstart', '.statistic_graph, .statistic_bars', function(e) {
	var original = e.originalEvent || e;
	var point = (original.touches && original.touches.length) ? original.touches[0] : original;
	inventory_chart_down = { x: point.clientX, y: point.clientY, at: Date.now() };
});
$(document).on('click', '.statistic_graph, .statistic_bars', function(m) {
	var g = this;
	var original = m.originalEvent || m;
	var point = { x: original.clientX, y: original.clientY };
	if (inventory_chart_down && (Date.now() - inventory_chart_down.at) < 1500) {
		if (Math.abs(point.x - inventory_chart_down.x) > 12 || Math.abs(point.y - inventory_chart_down.y) > 12) { return; }
	}
	var local = inventoryTipLocal(g, point);
	var hit = null;
	if (g.statistic_points) {
		var best = Infinity;
		g.statistic_points.forEach(function(p) {
			if (p.value === null) { return; }
			var d = Math.abs(p.x - local.x);
			if (d < best && d <= 20) { best = d; hit = p; }
		});
	}
	else if (g.statistic_bars) {
		g.statistic_bars.forEach(function(p) {
			if (!p || p.value === null) { return; }
			if (local.x >= p.x - p.half && local.x <= p.x + p.half) { hit = p; }
		});
	}
	if (!hit) { return; }
	var cell = $(this).closest('.inventory_details').find('.statistic_entry').filter(function() {
		return $(this).attr('zone') === hit.ts && $(this).attr('scope') === hit.scope;
	}).first();
	if (cell.length) { cell.trigger('click'); }
});
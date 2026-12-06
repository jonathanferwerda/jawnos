// What every layout printer, the desk's own paints and the app charts share:
// the header band, the press that opens a window, and the resize watcher a
// drawn chart registers with so a panel or window resize redraws it.
//
// This file stays in the core bundle. The six canvas printers (timeline,
// calendar, leaderboard, continent, clockface, narrator) load as one lazy
// chunk, but the desk draws without them: its background fallback paints the
// header and hangs the clothesline, and the rail's hit test and press live
// here. So the header band, its height, the hit-area list and the press that
// opens a window are all where a desk-only page already has them.

// The band above the clothesline is gone - the scope and the desk's birthday
// went with it - so nothing is reserved there unless a taskbar has taken the
// top edge; taskbar.js measures that and writes it back here.
var headerHeight = 0;

// The hit areas the printers push and the clothesline reads: [left, top,
// right, bottom, row]. The chunk re-initialises it when it loads, before the
// first draw; a desk page keeps this one and only ever holds clothes.
var appPosition = [];

function headerPrinter(ctx,appts,title) {
	var canvas = document.getElementById(title.toLowerCase());
	$('#' + title.toLowerCase()).show();

	var formatted_time = fixedTimeString(numeral(appts['__specs']['timestamp']).value());
	// the clock lives in the taskbar while there is one - it reads the raw
	// timestamp so a phone can wear its shorter two-line face - and the header
	// span keeps only the clock's fallback home for when that bar is set away
	var clock_in_bar = (typeof jawnosClockInTaskbar == 'function') && jawnosClockInTaskbar();
	var clock_stamp = numeral(appts['__specs']['timestamp']).value();
	var clock_stationary = (appts['__specs']['time_machine_stationary'] == 1);
	if (typeof jawnosClockAnchorSet == 'function') { jawnosClockAnchorSet(clock_stamp, clock_stationary); }
	else if (typeof jawnosClockShow == 'function') { jawnosClockShow(clock_stamp); }
	$('#header').html(clock_in_bar ? '' : formatted_time);

	// the divider under the old header text - a moveTo alone never drew a line -
	// stands only while a top taskbar has lifted the rows down. It wears a mid-tone
	// of the theme's own colour (the ink is black on a light desk), with the
	// contrasting halo beneath it over a background picture.
	if (headerHeight > 0) {
		var ink = (typeof jawnosPrinterLine == 'function') ? jawnosPrinterLine() : jawnosInk();
		var halo = typeof jawnosPrinterHalo == 'function' ? jawnosPrinterHalo() : undefined;
		ctx.save();
		ctx.beginPath();
		ctx.moveTo(0, headerHeight);
		ctx.lineTo(canvas ? canvas.width : $(window).width(), headerHeight);
		if (halo) {
			ctx.strokeStyle = halo;
			ctx.lineWidth = 14;
			ctx.stroke();
		}
		ctx.strokeStyle = ink;
		ctx.lineWidth = 10;
		ctx.stroke();
		ctx.restore();
	}
	reservedSpots['header'] = Math.max(0, headerHeight - 4);
}

// The canvas press that opens a window. It lives here, in the core bundle,
// because the desk draws its rail without ever loading the layout chunk; the
// printer canvases answer through the same handlers when they are drawn.
$(document).on('click', '.background', function (e) {
	// a mouse grab that moved the timeline ends with a click; it is not a
	// selection of whatever the pointer happened to stop on
	if (clothesLinePos['dragged']) {
		clothesLinePos['dragged'] = 0;
		return;
	}
	var scroll = $(document).scrollTop();
	var x = e.clientX - numeral($(this).css('left')).value();
	var y = (e.clientY + scroll);


	var printer = localStorage.getItem('layout');
	var app_clicked = 0;
	// both glides run on requestAnimationFrame now; cancelAnimationFrame is how
	// they stop (clearInterval on a frame handle does nothing)
	cancelAnimationFrame(clothesLinePos['smoothScrolling']);
	cancelAnimationFrame(clothesLinePos['timelineSmoothScrolling']);
	$.each(appPosition, function(i,o) {
		if (o[0] < x && o[2] > x &&
					o[1] < y && o[3] > y) {
			app_clicked = 1;
			var timestamp = Date.now();
			// the press answers on the thing it landed on - the dot and its words, or
			// the clockface dot and label, grow for half a second; a garment wearing
			// a material goes down instead, while plain, round and classic garment
			// tiles still grow and wear a thicker edge. An entry may carry its own
			// magnify box as a sixth element (the timeline's rows do: the whole row
			// answers the click, but only its compact dot-and-words item should grow)
			var magnify_rect = (o.length > 5 && o[5]) ? o[5] : o;
			// the press outline follows a garment's pill shape; the other canvas
			// items keep their gently rounded corners
			var magnify_radius = (o[4] && o[4]['type'] == 'clothes')
				? Math.min(magnify_rect[2] - magnify_rect[0], magnify_rect[3] - magnify_rect[1]) / 2
				: 10;
			// a garment wearing a material goes down like a key: its raised sheen
			// becomes an inset shade while it is pressed. Plain, round and classic
			// keep the original grow-on-press.
			var textured_clothes = (o[4] && o[4]['type'] == 'clothes')
				&& typeof jawnosTextureBare == 'function'
				&& typeof jawnosTextureCurrent != 'undefined'
				&& !jawnosTextureBare(jawnosTextureCurrent);
			if (textured_clothes && typeof jawnosClickPress == 'function') {
				jawnosClickPress(document.getElementById(printer), magnify_rect, 0.35, magnify_radius);
			}
			else if (typeof jawnosClickMagnify == 'function') {
				jawnosClickMagnify(document.getElementById(printer), magnify_rect, 0.5, (o[4] && o[4]['type'] == 'clothes') ? 4 : 0, magnify_radius);
			}
			// The pill is canvas paint, not an element, so this is where the
			// press can say which rectangle the window should pour out of. The
			// press point is in viewport units; the stored box is in the
			// canvas's own, so the zoom ratio puts the size in those units.
			if (typeof jawnosWindowOriginFromPoint == 'function') {
				var origin_canvas = document.getElementById(printer);
				if (origin_canvas && origin_canvas.getBoundingClientRect) {
					var origin_box = origin_canvas.getBoundingClientRect();
					var origin_zoom = (origin_canvas.offsetWidth ? origin_box.width / origin_canvas.offsetWidth : 1) || 1;
					var origin_app = (o[4] && o[4]['name']) || '';
					var origin_icon = (o[4] && o[4]['icon']) || '';
					if (!origin_icon && typeof jawnosWindowOriginIconForApp == 'function') {
						origin_icon = jawnosWindowOriginIconForApp(origin_app) || '';
					}
					var origin = jawnosWindowOriginFromPoint(
						e.clientX,
						e.clientY,
						(magnify_rect[2] - magnify_rect[0]) * origin_zoom,
						(magnify_rect[3] - magnify_rect[1]) * origin_zoom,
						magnify_radius * origin_zoom,
						origin_app,
						{
							icon: origin_icon,
							name: (o[4] && o[4]['formatted_name']) || origin_app
						}
					);
					// the canvas knows the pill right here, before the opener asks
					// for the window, so the preview can start at once - unless the
					// app is already on the desk, where the press raises that window
					// and windowTiledPress answers with its jiggle instead
					if (origin && typeof jawnosWindowEmergeGhostStart == 'function') {
						if (typeof jawnosWindowEmergeOpen == 'function' && jawnosWindowEmergeOpen(origin_app)) {
							// already on the desk: the press raises that window and the
							// desk answers with its jiggle - no preview for a second one
							if (typeof jawnosWindowEmergeRaise == 'function') { jawnosWindowEmergeRaise({ app: origin_app }); }
						}
						else {
							jawnosWindowEmergeGhostStart(origin);
						}
					}
				}
			}
			// A garment clicked on the rail is a clothesline open: name the source
			// so the house can pair it with a press that follows. Other canvases
			// (the timeline, the leaderboard) keep the generic source.
			var grab_source = (o[4] && o[4]['type'] == 'clothes') ? 'clothesline' : undefined;
			appointmentGrabber(o[4]['name'],timestamp,grab_source);
			return false;
		}
	});
	if (app_clicked == 0 && device == 'mobile' && typeof pseudonymHomeTapper == 'function') {
		// a finger has no hover: a tap on the dock's strip calls the row out, and
		// a tap on the background is what tucks it away again
		pseudonymHomeTapper(e.clientX, e.clientY);
	}

	$('.search_results').hide();

});

$(document).on('dblclick', '.background', function() {
	// back to the present, the same thing the now button does
	nowResetter();
});

$(document).on('mousemove', '.background', function(e) {
	var scroll = $(document).scrollTop();
	var x = e.clientX - numeral($(this).css('left')).value();
	var y = (e.clientY + scroll);
	var hovering = 0;
	$.each(appPosition, function(i,o) {
		if (o[0] < x && o[2] > x &&
			o[1] < y && o[3] > y) {
			hovering = 1;
		}
	});
	// an inline `auto` here outranks the body's cursor-set rule, so a pointer
	// resting on the timeline (or any printer canvas) fell back to the system
	// arrow. Both branches ask the set: the hand over an item, the desk's own
	// arrow over the rest of the canvas.
	if (hovering == 1) {
		$('.background').css({'cursor': 'var(--jawnos-cursor-pointer, pointer)'});
	}
	else {
		$('.background').css({'cursor': 'var(--jawnos-cursor-default, default)'});
	}
});

// ---------------------------------------------------------------------------
// Canvas resizes
//
// A chart measured its canvas when it drew, so resizing the browser window or a
// panel inside the desk left the backing store at the old size and the browser
// stretched it. A draw registers its own callback here; a ResizeObserver on the
// canvas's parent then runs the latest callback again at the new CSS size. The
// canvas itself is not observed - setting its backing store must not feed back
// into the observer - and a window.resize listener covers a browser without one.
// A redraw is skipped while the panel is hidden and when the CSS size has not
// changed, so a re-render or a draw that does not resize costs nothing.
var jawnosCanvasCharts = [];
var jawnosCanvasParents = [];
var jawnosCanvasObserver = null;
var jawnosCanvasResizeTimer = 0;
var jawnosCanvasWindowWatched = false;

function jawnosCanvasMeasure(canvas) {
	var box = canvas.getBoundingClientRect();
	return { wide: Math.round(box.width), tall: Math.round(box.height) };
}

function jawnosCanvasConnected(canvas) {
	if (!canvas) { return false; }
	if (canvas.isConnected !== undefined) { return canvas.isConnected; }
	return document.documentElement.contains(canvas);
}

// Forget the containers no registered canvas lives in any more: a closed panel
// must not keep its observer. A new element for the same panel registers anew.
function jawnosCanvasPrune() {
	if (!jawnosCanvasObserver) { return; }
	var active = [];
	for (var i = 0; i < jawnosCanvasCharts.length; i++) {
		var parent = jawnosCanvasCharts[i].canvas.parentNode;
		if (parent && active.indexOf(parent) < 0) { active.push(parent); }
	}
	for (var p = jawnosCanvasParents.length - 1; p >= 0; p--) {
		if (active.indexOf(jawnosCanvasParents[p]) < 0) {
			jawnosCanvasObserver.unobserve(jawnosCanvasParents[p]);
			jawnosCanvasParents.splice(p, 1);
		}
	}
}

function jawnosCanvasRedraw() {
	jawnosCanvasResizeTimer = 0;
	var charts = jawnosCanvasCharts.slice();
	for (var i = 0; i < charts.length; i++) {
		var chart = charts[i];
		if (!jawnosCanvasConnected(chart.canvas)) { continue; }
		var size = jawnosCanvasMeasure(chart.canvas);
		// a hidden panel measures nothing; its last drawing is still correct
		if (!size.wide || !size.tall) { continue; }
		if (size.wide === chart.wide && size.tall === chart.tall) { continue; }
		chart.wide = size.wide;
		chart.tall = size.tall;
		try { chart.draw(); } catch (error) {}
	}
	// drop canvases whose panel re-rendered them away, keep anything a draw
	// registered while this pass ran
	jawnosCanvasCharts = jawnosCanvasCharts.filter(function(chart) {
		return jawnosCanvasConnected(chart.canvas);
	});
	jawnosCanvasPrune();
}

// Resizes arrive in bursts; wait for the layout to settle, then redraw once.
function jawnosCanvasSchedule() {
	if (jawnosCanvasResizeTimer) { clearTimeout(jawnosCanvasResizeTimer); }
	jawnosCanvasResizeTimer = setTimeout(jawnosCanvasRedraw, 80);
}

// A draw calls this with the callback that paints it. The same canvas element
// keeps one record, so re-rendering a panel never stacks a second observer; the
// callback is replaced with the latest one, which carries the current data.
function jawnosCanvasResizeWatch(canvas, draw) {
	if (!canvas || typeof draw !== 'function') { return; }
	var chart = canvas._jawnosCanvasChart;
	if (!chart) {
		chart = { canvas: canvas, draw: draw };
		canvas._jawnosCanvasChart = chart;
		jawnosCanvasCharts.push(chart);
	}
	chart.draw = draw;
	var size = jawnosCanvasMeasure(canvas);
	chart.wide = size.wide;
	chart.tall = size.tall;
	if (typeof ResizeObserver === 'function') {
		if (!jawnosCanvasObserver) {
			jawnosCanvasObserver = new ResizeObserver(function() { jawnosCanvasSchedule(); });
		}
		var parent = canvas.parentNode;
		if (parent && jawnosCanvasParents.indexOf(parent) < 0) {
			jawnosCanvasParents.push(parent);
			jawnosCanvasObserver.observe(parent);
		}
	}
	if (!jawnosCanvasWindowWatched && window.addEventListener) {
		window.addEventListener('resize', jawnosCanvasSchedule);
		jawnosCanvasWindowWatched = true;
	}
	jawnosCanvasPrune();
}

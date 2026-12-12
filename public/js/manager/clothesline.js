/* [[js-split]]
   clothesline.js is part 1. The rest live in clothesline/ in name order:
     01_timeline.js - timeline fetch positions prefetch scroll - glide and fling - clothesline and clothes picker
   /js/manager/bundle.js concatenates the index and these parts.
   [[/js-split]] */
// The rail's band height is a misc setting (seeded into jawnos_bar_settings by
// the layout); clothesLineHeight is what the printers actually read, and it is
// held at 0 whenever the desk wears no rail at all.
var clothesLineBaseHeight = (typeof jawnos_bar_settings != 'undefined' && parseInt(jawnos_bar_settings['clothesline_height'])) || 40;
// The rail is worn unless the person turned it off beside the time machine. A
// hidden rail keeps its height for when it comes back, but the printers reserve
// nothing for it while clothesLineHeight is 0.
var clotheslineEnabled = (typeof jawnos_bar_settings == 'undefined' || jawnos_bar_settings['clothesline_on'] !== 'off');
var clothesLineHeight = clotheslineEnabled ? clothesLineBaseHeight : 0;
var clothesLinePos = {
	x: 0, 
	y: 0, 
	minHeight: 0, 
	maxHeight: 0, 
	lastBX: undefined, 
	lastX: undefined, 
	moving: Date.now() - 300, 
	startMove: undefined,
	exists: 0,
	opened: 0,
	bordersize: 5,
	// whether the wheel at hand belongs to a trackpad. Seeded from the last
	// session and settled by wheelKind() below; while it is set, the press-and-
	// drag grab stands down, since a swipe already moves the canvas.
	trackpad: localStorage.getItem('trackpad') == 'yes'
};
var wardrobe = [];
var hangingClothes = 0;

// The timeline is at rest when nothing has moved it for a settle and no grab is
// in hand. The settle is short on purpose: the poll's corrections only need the
// gesture to be over before they land, and a shorter one lets the view answer
// the server sooner after a touch. A finger resting on the canvas counts as
// motion (the touchstart below), so the settle only has to cover the gap
// between events.
var clothesLineRest = 150;
function clothesLineAtRest() {
	return clothesLinePos['moving'] + clothesLineRest < Date.now() && clothesLinePos['lastBX'] == undefined;
}

// What the keyboard's config keeps per device, seeded into keyboard_sensitivity
// by the layout: a swipe is damped to this much of the finger travel, and the
// clothesline's drag to that much of its own. The fallbacks are what the two
// were before either could be set.
function keyboardSensitivity(setting, fallback) {
	var set = (typeof keyboard_sensitivity != 'undefined') ? numeral(keyboard_sensitivity[setting]).value() : NaN;
	return (isFinite(set) && set > 0) ? set : fallback;
}
var trackpadSensitivity = keyboardSensitivity('trackpad', .02);
var clotheslineSensitivity = keyboardSensitivity('clothesline', .4);

// The rail-height slider previews here as it is dragged: the configured value is
// kept and the rail redrawn at once. A desk with no rail stays at 0 - the height
// only matters once something is hanging.
function jawnosClotheslineHeightApply(px) {
	px = parseInt(px, 10);
	clothesLineBaseHeight = (isFinite(px) && px > 0) ? px : 40;
	if (!clotheslineEnabled) { return; }
	if (wardrobe && wardrobe.length) {
		clothesLineHeight = clothesLineBaseHeight;
		if (typeof clotheslineHanger == 'function') { clotheslineHanger(wardrobe); }
	}
}
// The switch beside the time machine. Turning the rail off gives its band back
// to the view at once; turning it on hangs it again at its configured height.
function clotheslineToggleApply(value) {
	clotheslineEnabled = (value !== 'off');
	clothesLineHeight = clotheslineEnabled ? clothesLineBaseHeight : 0;
	if (!clotheslineEnabled) {
		clothesLinePos['exists'] = 0;
		clothesLinePos['maxHeight'] = clothesLinePos['minHeight'] = headerHeight;
	}
	if (typeof graphicalize == 'function' && typeof response != 'undefined' && response && response.appts) {
		graphicalize();
	}
	else if (clotheslineEnabled && typeof clotheslineHanger == 'function') {
		clotheslineHanger(wardrobe);
	}
}
// A head is hung once per step, but it can reach a desk more than once as the
// machine that pressed and the machines that synced the same press answer it.
// The rail used to take each one as it came, so two lines a breath apart moved
// the pill under a finger. Hold the newest line for a moment and while a
// pointer is down; a burst then lands as one redraw.
var clotheslineHeadPending = null;
var clotheslineHeadTimer = null;
var clotheslineHeadDown = 0;
function clotheslineHeadApply(clothes) {
	clotheslineHeadPending = clothes || [];
	if (clotheslineHeadTimer) { clearTimeout(clotheslineHeadTimer); }
	clotheslineHeadTimer = setTimeout(clotheslineHeadSettle, 400);
}
function clotheslineHeadSettle() {
	clotheslineHeadTimer = null;
	if (clotheslineHeadDown) { return; }
	if (clotheslineHeadPending === null) { return; }
	var clothes = clotheslineHeadPending;
	clotheslineHeadPending = null;
	if (typeof clotheslineEnabled != 'undefined' && typeof clothesLineBaseHeight != 'undefined') {
		clothesLineHeight = (clotheslineEnabled && clothes.length) ? clothesLineBaseHeight : 0;
	}
	if (typeof clotheslineHanger == 'function') { clotheslineHanger(clothes); }
	if (typeof deskPosition == 'function') { deskPosition(); }
}
if (typeof document != 'undefined' && document.addEventListener) {
	// a press anywhere on the desk holds the line still until the finger lifts
	document.addEventListener('pointerdown', function(){ clotheslineHeadDown = 1; }, true);
	document.addEventListener('pointerup', function(){
		clotheslineHeadDown = 0;
		if (clotheslineHeadPending !== null) { clotheslineHeadApply(clotheslineHeadPending); }
	}, true);
	document.addEventListener('pointercancel', function(){
		clotheslineHeadDown = 0;
		if (clotheslineHeadPending !== null) { clotheslineHeadApply(clotheslineHeadPending); }
	}, true);
}
function clotheslineHanger(clothes) {
	if (!clotheslineEnabled) {
		clothesLinePos['exists'] = 0;
		clothesLinePos['maxHeight'] = clothesLinePos['minHeight'] = headerHeight;
		// the band is gone: let the desk lay its tiled windows out under the line
		// that is left, instead of keeping the rail's place
		if (typeof windowTopLineApply == 'function') { windowTopLineApply(); }
		return;
	}

	if (hangingClothes == 0) {
		hangingClothes = 1;
		// a missing list must not throw here - the caller dies with it and then
		// nothing else on the canvas gets printed either
		if (!clothes) { clothes = []; }
		wardrobe = clothes;
		var layout = localStorage.getItem('layout');
		var canvas = layout ? document.getElementById(layout) : undefined;
		if (!canvas) { hangingClothes = 0; return; }
		ctx = canvas.getContext('2d');
		// the garments wear the Button Border width; windows.js reads the same
		// figure when it reserves the band under the rail
		clothesLinePos['bordersize'] = (typeof jawnosButtonBorderWidth == 'function') ? jawnosButtonBorderWidth() : clothesLinePos['bordersize'];
		// each garment is as wide as its own name, so the full name always fits.
		// The label is measured in the material's own font (the same one the
		// label printer uses) and the tile keeps a minimum width for short names.
		var gap = 4;
		var itemPad = 20;
		var minItemWidth = 96;
		var widths = [];
		var offsets = [];
		var totalWidth = 0;
		$.each(clothes, function(i,v) {
			var label = (v && v['formatted_name'] != null) ? ('' + v['formatted_name']) : '';
			var labelWidth = (typeof jawnosTextureMeasure == 'function') ? jawnosTextureMeasure(ctx, label) : (label.length * 8);
			var itemWidth = Math.max(minItemWidth, Math.ceil(labelWidth) + (itemPad * 2) + (gap * 2));
			offsets.push(totalWidth);
			widths.push(itemWidth);
			totalWidth += itemWidth;
		});
		// The anticipatory steps are marked `head`; the divider sits where they
		// end and the alphabetical rest begins. With no head or no rest there is
		// no boundary to draw.
		var headCount = 0;
		while (headCount < clothes.length && clothes[headCount]['head']) { headCount++; }
		var divider = (headCount > 0 && headCount < clothes.length) ? offsets[headCount] : undefined;
		// The line opens at its own beginning: the first pill's left edge sits at
		// the left of the view, so the anticipatory head reads from its first step
		// without a walk back from the divider. A later poll, a drag or a glide
		// keeps the place the person left.
		if (!clothesLinePos['opened'] && canvas.width) {
			clothesLinePos['x'] = 0;
			clothesLinePos['opened'] = 1;
		}
		// Keep at least one garment on screen: however far a drag or a glide pushes
		// the line, the row can never be scrolled off into empty space. The first
		// tile is pinned so its left edge stays inside the right of the canvas, and
		// the last so its right edge stays inside the left; between those bounds an
		// item always fills the view.
		if (clothes.length > 0 && canvas.width) {
			var minX = -(totalWidth - widths[widths.length - 1]);
			var maxX = canvas.width - widths[0];
			if (maxX < minX) { maxX = minX; }
			if (clothesLinePos['x'] > maxX) { clothesLinePos['x'] = maxX; }
			if (clothesLinePos['x'] < minX) { clothesLinePos['x'] = minX; }
		}
		// Each garment is now its own solid coloured tile, so it no longer floats
		// over the page: a tile border wears the themed ink and the label wears
		// jawnosContrastInk of the tile's own fill. No halo here - a label that
		// already sits on an opaque fill does not need a stroke, and the stroke
		// just reads as a white (or black) fringe around the text.
		var ink = jawnosInk();

		var minHeight = headerHeight;
		var maxHeight = minHeight + (clothesLineHeight);
		clothesLinePos['minHeight'] = minHeight;
		clothesLinePos['maxHeight'] = maxHeight;
		if (clothes.length > 0) {
			clothesLinePos['exists'] = 1;
			ctx.clearRect(0,minHeight,canvas.width,clothesLineHeight);
		}

		ctx.strokeStyle = ink;
		ctx.lineWidth = clothesLinePos['bordersize'];

		// draw nothing outside the band that clearRect just emptied. The material
		// panes carry a drop shadow, and the blur below the last row used to fall
		// into the timeline; each scroll painted it again, so it piled up into the
		// black line under the rail until a full-redraw (the next calculator())
		// wiped the canvas.
		ctx.save();
		ctx.beginPath();
		ctx.rect(0, minHeight, canvas.width, clothesLineHeight);
		ctx.clip();

		// The timeline's centre rail is cleared with the band above; put it back
		// before the garments go on, so it reaches the taskbar and a tile still
		// hangs in front of it.
		if (canvas.id == 'timeline' && clothesLineHeight > 0 && typeof jawnosTimelineRail == 'function') {
			jawnosTimelineRail(ctx, minHeight, maxHeight);
		}

		// each garment takes the desk's material (the Misc Texture setting):
		// plain is the original flat tile, round is a solid rounded pill, and the
		// rest are panes of glass, paper, fabric, wood or metal with the app's
		// colour breathing through them
		var pad = 1;
		// air between the top edge - or the taskbar when it takes the top edge - and
		// the garments, so a top bar never tucks the rail under itself
		var topGap = (typeof clothesLineTopGap != 'undefined') ? clothesLineTopGap : 6;
		// the pill's window shadow (texture.js) needs air under the tile: the band
		// is clipped at its foot, so a blur with nowhere to fall is cut off square
		// where the rail meets the timeline
		var shadowGap = Math.min(6, Math.max(2, Math.round(clothesLineHeight * 0.14)));
		$.each(clothes, function(i,v) {

			// a soft bar where one wave of the routine ends and the next begins:
			// the head is read as stretches of the day, not one run of pills, so
			// the eye can find the wake-up, the lunch, the evening at a glance
			if (i > 0 && v['head'] && clothes[i - 1]['head']
				&& v['wave'] !== undefined && clothes[i - 1]['wave'] !== undefined
				&& v['wave'] != clothes[i - 1]['wave']) {
				var waveX = offsets[i] + clothesLinePos['x'];
				var waveTop = minHeight + pad + topGap;
				var waveHeight = Math.max(8, clothesLineHeight - (pad * 2) - topGap - shadowGap);
				ctx.save();
				ctx.globalAlpha = 0.18;
				ctx.fillStyle = ink;
				ctx.fillRect(waveX - 0.5, waveTop, 1, waveHeight);
				ctx.restore();
			}

			v['type'] = 'clothes';
			var clothingDrive = [];
			$.each(appPosition, function(ie,ve) {
				if (v['app'] == ve[4]['app'] && v['type'] == 'clothes') {
					clothingDrive.push(ie);
				}
			});
			$.each(clothingDrive.reverse(), function(ie,ve) {
				appPosition.splice(ve,1);
			});
			var startW = offsets[i] + clothesLinePos['x'];
			var endW = startW + widths[i];
			var bx = startW + gap;
			var by = minHeight + pad + topGap;
			var bw = widths[i] - (gap * 2);
			var bh = Math.max(8, clothesLineHeight - (pad * 2) - topGap - shadowGap);

			var tile_colour = (typeof jawnosApptColour == 'function' ? jawnosApptColour(v) : v.colour) || 'yellow';
			var darkTheme = (typeof jawnosContrastInk == 'function' && jawnosContrastInk(ink) === '#000000');
			if (typeof jawnosTexturePill == 'function') {
				jawnosTexturePill(ctx, bx, by, bw, bh, tile_colour, darkTheme);
				jawnosTextureLabel(ctx, v.formatted_name, bx, by, bw, bh, darkTheme, tile_colour);
			}
			else {
				// an older bundle without texture.js: keep the rail alive
				var edge_colour = (typeof jawnosButtonBorderColour == 'function') ? jawnosButtonBorderColour() : '';
				ctx.save();
				ctx.beginPath();
				roundRectPath(ctx, bx, by, bw, bh, bh / 2);
				ctx.fillStyle = tile_colour;
				ctx.fill();
				ctx.lineWidth = 1;
				ctx.strokeStyle = edge_colour || ink;
				ctx.stroke();
				ctx.fillStyle = (typeof jawnosContrastInk == 'function') ? jawnosContrastInk(tile_colour) : ink;
				ctx.fillText(v.formatted_name, bx + 10, by + (bh / 2) + 7);
				ctx.restore();
			}

			appPosition.push([bx , by , bx + bw, by + bh, v]);
		});
		// the rule between the anticipatory steps and the alphabetical rest. It is
		// the seam the eye reads the whole rail by, so it is a little heavier than
		// the soft bars between one wave of the day and the next.
		if (divider != undefined) {
			var barX = divider + clothesLinePos['x'];
			var barTop = minHeight + pad + topGap;
			var barHeight = Math.max(8, clothesLineHeight - (pad * 2) - topGap - shadowGap);
			ctx.save();
			ctx.globalAlpha = 0.4;
			ctx.fillStyle = ink;
			ctx.fillRect(barX - 2, barTop, 4, barHeight);
			ctx.restore();
		}
		// the day's window flow, a few quiet pixels along the rail's foot. It is
		// painted inside the band just cleared and clipped, so it can never move a
		// pill or grow the rail. On a very short rail the garments' own minimum
		// height reaches the foot, so the band waits for a clean margin.
		var flowBand = Math.max(2, Math.min(4, Math.round(clothesLineHeight * 0.08)));
		var flowFoot = minHeight + pad + topGap + Math.max(8, clothesLineHeight - (pad * 2) - topGap - shadowGap);
		if (clothes.length > 0 && maxHeight - flowFoot >= flowBand && typeof clotheslineFlowPaint == 'function') {
			clotheslineFlowPaint(ctx, minHeight, maxHeight, canvas.width);
		}
		ctx.restore();
		hangingClothes = 0;
	}
	// This paint may have hung the band for the first time since the reload, or
	// moved it (a new height, a bar that just took the edge). Windows already
	// placed keep the line they were given, so re-anchor the piles now.
	if (typeof windowTopLineApply == 'function') { windowTopLineApply(); }
}

// The day's window flow, as a quiet band along the rail's foot. The rail reply
// (action_25345) carries flow_spans as [ from_ms, to_ms, open_flag, app ] per
// window span, today only, an open span running to now, plus flow_day, the
// house clock's [ day_from_ms, day_to_ms ]. Nothing here names an app: a span
// takes the colour of the rail tile that wears its app, and the themed ink
// when the rail has no tile for it.
var clotheslineFlowSpans = [];
var clotheslineFlowDay = undefined;

// Take a rail reply's flow. An older server sends neither, and a reply without
// a usable day leaves what the rail already has alone: the band is optional.
function clotheslineFlowSet(spans, day) {
	if (!(spans instanceof Array) || !(day instanceof Array) || day.length < 2) { return; }
	var from = Number(day[0]);
	var to = Number(day[1]);
	if (!isFinite(from) || !isFinite(to) || !(to > from)) { return; }
	clotheslineFlowSpans = spans;
	clotheslineFlowDay = [ from, to ];
}

// Every app's colour, read from the rail's own clothes rather than a table of
// names: a garment is the same setting the server sent as clothesline, so this
// is runtime data end to end.
function clotheslineFlowColours() {
	var colours = {};
	if (typeof wardrobe == 'undefined' || !wardrobe || !wardrobe.length) { return colours; }
	$.each(wardrobe, function(i, v) {
		if (!v) { return true; }
		var app = '' + (v['app'] || '');
		if (!app) { return true; }
		colours[app] = (typeof jawnosApptColour == 'function' ? jawnosApptColour(v) : v['colour']) || v['colour'] || '';
		return true;
	});
	return colours;
}

// Paint the day across the bottom few pixels of the rail's band. The caller has
// already cleared and clipped that band, so this can only overpaint it; it never
// changes the height, the pills or the hit-testing. One bar per span, low alpha,
// a still-open span a little brighter.
function clotheslineFlowPaint(context, minHeight, maxHeight, width) {
	if (!context || !clotheslineFlowSpans || !clotheslineFlowSpans.length) { return; }
	if (!(clotheslineFlowDay instanceof Array) || clotheslineFlowDay.length < 2) { return; }
	var dayFrom = clotheslineFlowDay[0];
	var dayTo = clotheslineFlowDay[1];
	var dayLength = dayTo - dayFrom;
	if (!(dayLength > 0) || !(width > 0) || !(maxHeight > minHeight)) { return; }
	var bandHeight = Math.max(2, Math.min(4, Math.round(clothesLineHeight * 0.08)));
	var bandY = maxHeight - bandHeight;
	var colours = clotheslineFlowColours();
	var fallback = (typeof jawnosInk == 'function') ? jawnosInk() : '#888888';
	context.save();
	$.each(clotheslineFlowSpans, function(i, span) {
		if (!span || span.length < 2) { return true; }
		var from = Number(span[0]);
		var to = Number(span[1]);
		if (!isFinite(from) || !isFinite(to)) { return true; }
		from = Math.max(dayFrom, Math.min(dayTo, from));
		to = Math.max(from, Math.min(dayTo, to));
		var x = ((from - dayFrom) / dayLength) * width;
		var w = ((to - from) / dayLength) * width;
		if (w < 1) { w = 1; }
		if (x + w > width) { x = width - w; }
		if (x < 0) { x = 0; }
		var app = '' + (span[3] == null ? '' : span[3]);
		context.globalAlpha = span[2] ? 0.55 : 0.32;
		context.fillStyle = colours[app] || fallback;
		context.fillRect(x, bandY, w, bandHeight);
		return true;
	});
	context.restore();
}


$(document).on('touchmove', '.background', function(m) {
	var w = $(this);
	var id = $(this).attr('id');
	clothesLinePos['moveTimeout'] = timestamp;
	var x = m.originalEvent.clientX;
	var y = m.originalEvent.clientY;
	if (m.originalEvent.targetTouches) {
		x = m.originalEvent.targetTouches[0].clientX;
		y = m.originalEvent.targetTouches[0].clientY;
	}
	x = numeral(x - w.offset().left).value();
	y = numeral(y - w.offset().top).value();
	if ((y <= clothesLinePos['maxHeight'] && y >= clothesLinePos['minHeight']) && (clothesLinePos['startMove'] == undefined || clothesLinePos['startMove'] == 'clothesline')) {
		if (clothesLinePos['lastX'] == undefined) {
			clothesLinePos['lastX'] = x;
		}
		if (clothesLinePos['startMove'] == undefined) {
			clothesLinePos['startMove'] = 'clothesline';
		}
		var mouseDiff = x - clothesLinePos['lastX'];
		clothesLinePos['lastX'] = x;
		clothesLinePos['x'] += mouseDiff;
		clothesLinePos['y'] = y;
		if (clothesLinePos['startMove'] == 'clothesline') {
			clotheslineScroller(x,y,(mouseDiff * clotheslineSensitivity));
		}
	}
	else if ((y >= clothesLinePos['maxHeight'] && (id == 'timeline' || id == 'clockface')) && ( clothesLinePos['startMove'] == undefined || clothesLinePos['startMove'] == 'canvas')) {
		clothesLinePos['moving'] = Date.now();
		if (clothesLinePos['lastBX'] == undefined) {
				clothesLinePos['lastBX'] = x;
		}
		var mouseDiff = (x - clothesLinePos['lastBX']);
		clothesLinePos['lastBX'] = x;
		if (clothesLinePos['startMove'] == undefined) {
			clothesLinePos['startMove'] = 'canvas';
		}
		if (clothesLinePos['startMove'] == 'canvas') {

			if (id == 'timeline') {
				clothesLinePos['canvasMoved'] = 1;
				timelineScroller({ mousediff: mouseDiff });
			}
			else if (id == 'clockface') {
				clockfaceScroller({ mousediff: diff });
			}
		}
	}

});

// A finger down is not rest, whatever it does next: without this, a finger that
// never moves is invisible to the guard, and the server's slide could set the
// view going under it. The mouse's own press marks the same state in the
// mousedown below.
$(document).on('touchstart', '.background', function (m) {
	var w = $(this);
	if (w.attr('id') != 'timeline') { return; }
	var touch = (m.originalEvent.touches && m.originalEvent.touches[0]) || m.originalEvent;
	if (!touch) { return; }
	var y = numeral(touch.clientY - w.offset().top).value();
	if (y < clothesLinePos['maxHeight']) { return; }
	clothesLinePos['canvasMoved'] = 0;
	clothesLinePos['moving'] = Date.now();
});

// A mouse drag on the canvas below the clothesline is a grab: it slides the
// timeline and glides, exactly like a touch drag. The wheel is not a grab - it
// stays a regular scroll.
$(document).on('mousedown', '.background', function(m) {
	var w = $(this);
	if (w.attr('id') != 'timeline' || m.which != 1) { return; }
	// a trackpad moves the canvas with its swipe, so once one has been seen the
	// press-and-drag grab would only be in the way
	if (clothesLinePos['trackpad']) { return; }
	var y = numeral(m.clientY - w.offset().top).value();
	if (y < clothesLinePos['maxHeight']) { return; }
	clothesLinePos['moving'] = Date.now();
	clothesLinePos['mouseDrag'] = 1;
	clothesLinePos['dragged'] = 0;
	clothesLinePos['canvasMoved'] = 0;
	clothesLinePos['lastBX'] = numeral(m.clientX - w.offset().left).value();
});

$(document).on('mousemove', '.background', function(m) {
	if (!clothesLinePos['mouseDrag'] || clothesLinePos['lastBX'] == undefined) { return; }
	var w = $(this);
	var x = numeral(m.clientX - w.offset().left).value();
	var mouseDiff = (x - clothesLinePos['lastBX']);
	clothesLinePos['lastBX'] = x;
	clothesLinePos['moving'] = Date.now();
	if (Math.abs(mouseDiff) > 1) { clothesLinePos['dragged'] = 1; }
	clothesLinePos['canvasMoved'] = 1;
	timelineScroller({ mousediff: mouseDiff });
});

$(document).on('mouseout touchend mouseup', '.background', function() {
	clothesLinePos['lastX'] = undefined;
	clothesLinePos['lastBX'] = undefined;
	clothesLinePos['startMove'] = undefined;
	clothesLinePos['mouseDrag'] = 0;
	//clothesLinePos['velocities'] = [];
	// the gesture is over; fill whatever it reached without waiting out the
	// poll's own interval (a press that never moved the canvas has nothing to
	// fill, so it does not ask)
	if (this.id == 'timeline' && clothesLinePos['canvasMoved']) {
		timelineSettleFetch();
	}
	clothesLinePos['canvasMoved'] = 0;
});

// A wheel is a `wheel` event in every engine that has one; `mousewheel` is only
// for an engine too old for it. Binding both would double up where one gesture
// is dispatched under both names, so let the engine pick.
var wheelEvent = ('onwheel' in document) ? 'wheel' : 'mousewheel';

$(document).on(wheelEvent, '.background', function(e) {
	clothesLinePos['moving'] = Date.now();
	var w = $(this);
	var id = $(this).attr('id');
	var o = e.originalEvent || e;

	// the browser's own pixels. jQuery copies neither deltaX/deltaY nor
	// wheelDelta onto its event object, so they are read from the original
	// event; an engine with only the legacy wheelDelta (a notch was 120 of
	// them, and moved the timeline 24 pixels) is converted to the same pixels.
	var deltaX = wheelNumber(o.deltaX);
	var deltaY = wheelNumber(o.deltaY);
	var wheelDelta = wheelNumber(o.wheelDelta);
	var wheelDeltaX = wheelNumber(o.wheelDeltaX);

	// the wheel says which device it came from, and only says it once in a while:
	// keep the answer for the session, and let the grab above read it
	var kind = wheelKind(deltaX, deltaY, wheelNumber(o.deltaMode));
	if (kind) {
		clothesLinePos['trackpad'] = (kind == 'trackpad') ? 1 : 0;
		localStorage.setItem('trackpad', clothesLinePos['trackpad'] ? 'yes' : 'no');
	}

	if (!deltaX && !deltaY && !wheelDelta && !wheelDeltaX) { return; }
	if (!wheelDelta) {
		wheelDelta = -5 * (Math.abs(deltaX) > Math.abs(deltaY) ? deltaX : deltaY);
	}
	if (!deltaX && !deltaY && (wheelDelta || wheelDeltaX)) {
		deltaX = -1 * (numeral(wheelDeltaX / 5).value());
		deltaY = -1 * (numeral(wheelDelta / 5).value());
	}

	var diff = -1 * (numeral(wheelDelta / 5).value());
	var x = (o.clientX != undefined) ? numeral(o.clientX).value() : mouse_position().x;
	var y = (o.clientY != undefined) ? numeral(o.clientY).value() : mouse_position().y;

	if (y <= clothesLinePos['maxHeight'] && y >= clothesLinePos['minHeight']) {
		if (clothesLinePos['startMove'] == undefined) {
			clothesLinePos['startMove'] = 'clothesline';
		}
		if (clothesLinePos['startMove'] == 'clothesline') {
			var source;
 			if (Math.abs(deltaY) > 4 && deltaX === 0) {
				source = 'mousewheel';
			}

			clotheslineScroller(x,y,(diff * clotheslineSensitivity), source);
		}
	}
	else if (y >= clothesLinePos['maxHeight'] && (id == 'timeline' || id == 'clockface')) {
		if (clothesLinePos['startMove'] == undefined) {
			clothesLinePos['startMove'] = 'canvas';
		}
		if (clothesLinePos['startMove'] == 'canvas') {
			if (id == 'timeline') {
				var motion = timelineWheelMotion(deltaX, deltaY);
				if (motion.glide) { timelineFling(motion.mousediff); }
				timelineScroller({ mousediff: motion.mousediff, source: motion.glide ? 'wheel' : 'mousewheel' });
				// the stream has no release: settle the view once the wheel (and the
				// glide it armed) has stopped moving it
				timelineSettleFetch();
			}
			else if (id == 'clockface') {
				clockfaceScroller({ mousediff: diff });
			}
		}
	}
	clothesLinePos['startMove'] = undefined;
});

function clotheslineScroller(x,y,diff,source) {
	if (y >= clothesLinePos['minHeight'] && y <= clothesLinePos['maxHeight']) {
		clothesLinePos['x'] = clothesLinePos['x'] + diff;
		clotheslineHanger(wardrobe);
		if (source != 'smoothScroll' && source != 'mousewheel') {
			// Glide to a stop on requestAnimationFrame instead of a 5ms interval: rAF
			// is capped at the screen refresh rate and pauses while the tab is hidden.
			// Keep the old timer's reach -- it moved `diff` and then decayed it by .97
			// every 5ms, so a flick travels 0.97/0.03 (~32x) its distance -- and only
			// spread that over however many frames the screen actually gives us.
			cancelAnimationFrame(clothesLinePos['smoothScrolling']);
			var last = undefined;
			var reach = .97 / .03;
			var glide = function(now) {
				if (Math.abs(diff) <= 0.09) {
					clothesLinePos['smoothScrolling'] = undefined;
					return;
				}
				if (last == undefined) { last = now; }
				var decay = Math.pow(.97, (now - last) / 5);
				last = now;
				var step = diff * reach * (1 - decay);
				diff = diff * decay;
				clothesLinePos['smoothScrolling'] = requestAnimationFrame(glide);
				clotheslineScroller(x,y,step,'smoothScroll');
			};
			clothesLinePos['smoothScrolling'] = requestAnimationFrame(glide);
		}
	}
}


function clockfaceScroller(data) {
	if (data.mousediff < 0) {
		localStorage.setItem('scrollPositioner', 	localStorage.getItem('scrollPositioner') * 1.05);
	}
	else {
		localStorage.setItem('scrollPositioner', 	localStorage.getItem('scrollPositioner') * .95);
	}
	graphicalize(response);
}

// How a wheel event moves the timeline: horizontal is a trackpad swipe that
// grabs the canvas, so it glides; anything vertical - a wheel, or a trackpad
// pushed up and down - is a plain scroll, and does not. Vertical keeps the
// direction the wheel has always had here: a notch that would walk a page up
// walks the timeline forward, as it does over the clothesline and the
// clockface. The deltas are the browser's own pixels.
//
// A trackpad's deltas are fine-grained and arrive in floods, and the flick it
// leaves behind carries well past the fingers, so a swipe is damped to a
// twentieth of the finger travel. Everything that follows - the move and the
// glide it is armed with - scales with trackpadSensitivity (above), which the
// keyboard's config sets. A positive deltaX - a scroll to the right in the
// DOM's own terms - walks the timeline back, the same way dragging the canvas
// to the right does.
function timelineWheelMotion(deltaX, deltaY) {
	if (Math.abs(deltaX) > Math.abs(deltaY)) {
		return { mousediff: trackpadSensitivity * (numeral(deltaX).value()), glide: 1 };
	}
	return { mousediff: numeral(deltaY).value(), glide: 0 };
}

// a number from an event field; a missing one is zero and never a NaN
function wheelNumber(v) {
	var n = numeral(v).value();
	return isFinite(n) ? n : 0;
}

// The browser will not say whether a wheel came from a trackpad or a mouse:
// PointerEvent.pointerType answers 'mouse' for both, and matchMedia only tells
// coarse from fine. The stream itself does say it. A mouse sends one coarse,
// whole-numbered notch at a time - tens of pixels straight down, and no
// sideways part - while a trackpad sends fine, often fractional pixels in
// floods, and only a trackpad leans sideways. An event only one of them could
// have produced settles the question; a slow, whole, small, vertical step is
// read as the trackpad, since a mouse has no notch that small.
function wheelKind(deltaX, deltaY, deltaMode) {
	if (!deltaX && !deltaY) { return undefined; }
	if (deltaX !== 0) { return 'trackpad'; }
	if (deltaMode !== 0) { return 'mouse'; }
	if (!Number.isInteger(deltaY)) { return 'trackpad'; }
	return Math.abs(deltaY) >= 40 ? 'mouse' : 'trackpad';
}

// The moments the payload in hand actually carries rows for. The server fetches
// rows whose own moment lies between the view's left edge and the fetch's right
// edge (fetch_start is only the prune floor, and a still-running row can push it
// years back, so it says nothing about what was fetched). Absolute moments, so
// a drag - which slides the view and its specs together - does not move it. A
// fetch is owed only when the visible window comes near one of these edges.

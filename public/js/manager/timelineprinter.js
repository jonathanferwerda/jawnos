// The timeline: one row per app, a dot per occurrence placed by its percent
// with the pseudonym's icon in its middle, money beside the dot, and the span
// from the start percent to the percent drawn as a faded band behind it. A
// percent runs over the scope either side of now: 1 is the rail, 2 is a scope
// ahead, 0 a scope behind, so now hangs mid-canvas with the future to its
// right. Rows begin under the header and the clothesline, and the canvas
// grows to hold every app.

// appPosition is declared in printer_state.js (core), so a desk page and the
// clothesline share the one list; timelinePrinter refills it on every draw.

// The vertical rail the rows hang from, in a mid-tone of the theme's own colour
// so it belongs to the scheme (the themed ink is black on a light desk, which
// drew a hard black bar). Over a background picture that colour can vanish, so
// the contrasting halo is laid underneath it first. The clothesline clears its
// own band after the timeline has drawn, so it calls this too - for the band it
// just emptied - to keep the rail running right up to the taskbar. It is a
// background guide, so it and its halo are drawn at 30%: opaque enough to tie
// the rows together, faint enough that a dot or a band crossing it stays the
// loudest mark.
function jawnosTimelineRail(ctx, fromY, toY) {
	var ink = (typeof jawnosPrinterInk == 'function') ? jawnosPrinterInk() : jawnosInk();
	var rail = (typeof jawnosPrinterLine == 'function') ? jawnosPrinterLine() : ink;
	var halo = typeof jawnosPrinterHalo == 'function' ? jawnosPrinterHalo() : undefined;
	ctx.save();
	ctx.globalAlpha = 0.3;
	ctx.lineCap = 'round';
	ctx.beginPath();
	ctx.moveTo(ctx.canvas.width / 2, fromY);
	ctx.lineTo(ctx.canvas.width / 2, toY);
	if (halo) {
		ctx.strokeStyle = halo;
		ctx.lineWidth = 12;
		ctx.stroke();
	}
	ctx.strokeStyle = rail;
	ctx.lineWidth = 8;
	ctx.stroke();
	ctx.restore();
}

// A compact signature of everything the timeline draw reads. A poll can land
// with identical data (a stationary view, or a slide that did not move a row)
// and redrawing the full-screen canvas then clears and paints the same pixels
// for nothing. The values are the ones the printer and its header use: the
// rows, ghosts and pseudonyms, the view's two ends, and the theme/texture that
// colour them.
function timelinePrintSignature(appts, scope) {
	var parts = [];
	var specs = (appts && appts['__specs']) || {};
	parts.push(specs['start'], specs['timestamp']);
	var pseudonyms = specs['pseudonyms'] || [];
	for (var pi = 0; pi < pseudonyms.length; pi++) {
		var pseudonym = pseudonyms[pi];
		if (!pseudonym) { continue; }
		parts.push(pseudonym['name'], pseudonym['icon']);
	}
	if (appts) {
		for (var app in appts) {
			if (!Object.prototype.hasOwnProperty.call(appts, app)) { continue; }
			if (app.match(/^__/)) { continue; }
			var v = appts[app];
			if (!v || !v['list'] || !v['list'].length) { continue; }
			var setting = v['setting'];
			parts.push(app, setting ? (setting['colour'] || '') : '-', setting ? (setting['dark_colour'] || '') : '-');
			for (var i = 0; i < v['list'].length; i++) {
				var l = v['list'][i];
				if (!l) { parts.push(''); continue; }
				parts.push(l['type'], l['formatted_name'] || '', l['formatted_item'] || '',
					l['total'] || '', l['amount'] || '', l['timestamp'] || '', l['duration'] || '',
					l[scope + '_percent'] || '', l[scope + '_start_percent'] || '');
			}
			var ghosts = v['ghosts'] || [];
			for (var g = 0; g < ghosts.length; g++) {
				var ghost = ghosts[g];
				if (!ghost) { continue; }
				parts.push('g', ghost['timestamp'] || '', ghost['duration'] || '', ghost[scope + '_start_percent'] || '');
			}
			parts.push('|');
		}
	}
	return parts.join('\u0001');
}

var timeline_paint_key = '';

function timelinePrinter(appts,sort,offset) {
	var scope = localStorage.getItem('scope');
	var canvas = document.getElementById('timeline');

	$('#timeline').show();
	var bgWidth = $('#background').width();
	var canvasWidth = bgWidth > 1 ? bgWidth : $(window).width();

	var rowHeight = 40;
	// the span's band is tall enough for the appointment's own name (20px type)
	// to sit inside it, rather than the name overflowing a thin line
	var bandHeight = 28;
	// the occurrence mark is the same one the other printers draw: the app's
	// colour in a disc with an ink edge. The pseudonym's icon sits in its
	// middle and is measured: its opaque ink is scaled to fill the disc, so a
	// plate or a bare glyph reaches the edge all round and no ring of the
	// appointment colour is left between the icon and the edge. The edge is
	// stroked over the icon's own rim afterwards - its outer half is the
	// crisp light/dark circle, and its inner half covers any light seam the
	// icon set leaves at its border. It is the Misc Button Border width, the
	// one the clothesline and every pressed control wear, floored at the
	// default so a zero setting cannot erase it.
	var dotRadius = 19;
	var dotRing = (typeof jawnosButtonBorderWidth == 'function') ? jawnosButtonBorderWidth() : 2;
	// the dot's crisp edge is never thinner than the default: a zero Button
	// Border must not leave the circle without its ring
	dotRing = Math.max(dotRing, 2);
	var dotHalo = 8;   // the theme's halo behind it, when the theme has one
	var dotIcon = 36;  // the box the icon's ink is scaled to
	var dotIconClip = dotRadius + (dotRing / 2); // the icon tucks under the edge
	var pad = 26;
	var top = headerHeight + clothesLineHeight + 26;
	var rows = 0;
	$.each(appts, function(i,v) {
		if ( i.match(/^__/) ) { return true; }
		if ( !v.setting || !v.list || v.list.length == 0 ) { return true; }
		rows++;
	});
	var needed = top + (rows * rowHeight) + pad;
	var windowHeight = $(window).height();
	var canvasHeight = (needed > windowHeight) ? needed : windowHeight;

	var ink = (typeof jawnosPrinterInk == 'function') ? jawnosPrinterInk() : jawnosInk();
	var darkTheme = (typeof jawnosDeskDark == 'function') ? jawnosDeskDark() : ((typeof jawnosTextureDark == 'function') ? jawnosTextureDark() : false);
	var halo = typeof jawnosPrinterHalo == 'function' ? jawnosPrinterHalo() : undefined;
	// the dot's ring is not optional: over a plain desk the theme may carry no
	// halo, so draw a light/dark one from the ink itself rather than leave the
	// dot without its edge
	if (!halo && typeof jawnosInkHalo == 'function') { halo = jawnosInkHalo(ink); }
	if (!halo) { halo = ink; }

	// The same data, theme and box are left alone - and a lost backing store
	// (released while hidden, or cleared by the browser) still repaints because
	// the canvas no longer matches the target box. Width and height are only
	// assigned when they actually move: assigning either clears the store.
	var themeKey = [
		canvasWidth, canvasHeight, scope, sort || '', offset || '',
		headerHeight, clothesLineHeight,
		ink, darkTheme ? 'dark' : 'light', halo || '',
		(typeof jawnosPrinterLine == 'function') ? jawnosPrinterLine() : '',
		dotRing,
		(typeof jawnosTextureCurrent != 'undefined') ? jawnosTextureCurrent : '',
		(typeof jawnos_clock_format != 'undefined') ? jawnos_clock_format : '',
		(typeof jawnos_clock_timezone != 'undefined') ? jawnos_clock_timezone : '',
		(typeof jawnosClockInTaskbar == 'function' && jawnosClockInTaskbar()) ? 'bar' : 'header'
	].join('|');
	var paint_key = themeKey + '|' + timelinePrintSignature(appts, scope);
	if (paint_key === timeline_paint_key
		&& canvas.width == canvasWidth && canvas.height == canvasHeight) { return; }
	timeline_paint_key = paint_key;

	appPosition = [];
	if (canvas.width != canvasWidth) { canvas.width = canvasWidth; }
	if (canvas.height != canvasHeight) { canvas.height = canvasHeight; }
	if (canvas.style && canvas.style.height !== (canvasHeight + 'px')) { canvas.style.height = canvasHeight + 'px'; }

	ctx = canvas.getContext('2d');
	ctx.clearRect(0,clothesLineHeight,canvas.width,canvas.height);
	ctx.beginPath();
	headerPrinter(ctx,appts,'Timeline');

	// the rail the rows are hung from runs from the top of the clothesline - the
	// taskbar's own edge when one is worn at the top - down to the canvas's foot
	jawnosTimelineRail(ctx, headerHeight, canvas.height);

	var placement_number = 0;
	var textPrinter = [];
	// a dot pinned to an edge belongs flush with it: the scale's ends are half a
	// dot wide - the widest ring it wears - so the whole circle stays visible
	var dotEdge = dotRadius + (halo ? dotHalo : dotRing) / 2;
	var column = canvas.width - dotEdge * 2;
	// the ring wears a soft glow in the appointment's colour, and the row's
	// words stand clear of it rather than starting inside the halo
	var glowReach = 12;
	var timelineGlow = function(cx, cy, colour, alpha) {
		var grad = ctx.createRadialGradient(cx, cy, dotEdge, cx, cy, dotEdge + glowReach);
		grad.addColorStop(0, colour);
		grad.addColorStop(1, 'rgba(0,0,0,0)');
		ctx.save();
		ctx.globalAlpha = (alpha == undefined) ? 0.35 : alpha;
		ctx.fillStyle = grad;
		ctx.beginPath();
		ctx.arc(cx, cy, dotEdge + glowReach, 0, (Math.PI * 2));
		ctx.fill();
		ctx.restore();
	};
	// a ghost carries no percent of its own: it is placed from its moment the way
	// an edge-pinned row is, clamped to the same 0..2 a true percent runs over
	var ghostPct = function(l) {
		var pct = parseFloat(l[scope + '_percent']);
		if ( !isFinite(pct) && isFinite(l['timestamp']) ) {
			pct = (l['timestamp'] - appts['__specs']['start']) / (appts['__specs']['timestamp'] - appts['__specs']['start']);
		}
		if ( !isFinite(pct) ) { pct = 0; }
		return Math.min(Math.max(pct, 0), 2);
	};

	$.each(appts, function(i,v) {
		if ( i.match(/^__/) ) { return true; }
		if ( !v.setting || !v.list || v.list.length == 0 ) { return true; }
		var colour = jawnosApptColour(v.setting) || ink;
		var rowY;
		if (v['placement_number']) {
			rowY = v['placement_number'];
		}
		else {
			rowY = top + (placement_number * rowHeight);
			placement_number++;
			v['placement_number'] = rowY;
		}
		var named = false;
		// the line answers to a click where it is actually drawn - the band, the dot
		// and the words beside it - the way a leaderboard row does. It used to be cut
		// down to the dot and the text, which left the appointment's own band
		// unclickable; the whole width of the canvas is just as wrong the other way,
		// so the row's extent is measured while it is drawn.
		var rowLeft;
		var rowRight;
		// the box the press grows: the dots and the words drawn beside them, but
		// never the duration band. A band can reach the rail, making the row
		// hundreds of pixels wide, and a uniform scale of a box that wide reads as
		// a horizontal stretch that drags the icon and the name off the edge; the
		// item itself (the dot, its icon and its label) is compact, so it grows
		// the way a garment does
		var magLeft;
		var magRight;

		$.each(v.list, function(n,l) {
			if ( !l ) { return true; }
			// the window itself has no percent for a row it fetched beyond an edge,
			// and such a row belongs stuck against that edge: the one just past the
			// right edge has always stuck there, and the one carrying a still-
			// running appointment now sticks to the left, its band reaching in to
			// the rail
			var pct = parseFloat(l[scope + '_percent']);
			if ( !isFinite(pct) && isFinite(l['timestamp']) ) {
				pct = (l['timestamp'] - appts['__specs']['start']) / (appts['__specs']['timestamp'] - appts['__specs']['start']);
			}
			if ( !isFinite(pct) ) { pct = 0; }
			pct = Math.min(Math.max(pct, 0), 2);

			var isDay = (l['type'] === 'day');
			var startPct = parseFloat(l[scope + '_start_percent']);
			if ( !isFinite(startPct) && l['duration'] && isFinite(l['timestamp']) ) {
				startPct = (l['timestamp'] - l['duration'] - appts['__specs']['start']) / (appts['__specs']['timestamp'] - appts['__specs']['start']);
			}
			if ( isFinite(startPct) ) {
				startPct = Math.min(Math.max(startPct, 0), 2);
			}

			// A day is a band between two midnights. Its mark rides the rail
			// while the view is inside the day, and the day's own middle when it
			// is not, so a future holiday stays on its date. Every other row
			// keeps its mark at the moment it names.
			var anchorPct = pct;
			if (isDay) {
				var edgeA = Math.min(pct, isFinite(startPct) ? startPct : pct);
				var edgeB = Math.max(pct, isFinite(startPct) ? startPct : pct);
				anchorPct = (edgeA <= 1 && 1 <= edgeB) ? 1 : ((edgeA + edgeB) / 2);
				anchorPct = Math.min(Math.max(anchorPct, 0), 2);
			}
			var x = dotEdge + (column * anchorPct / 2);
			rowLeft = (rowLeft == undefined) ? (x - dotRadius) : Math.min(rowLeft, x - dotRadius);
			rowRight = (rowRight == undefined) ? (x + dotRadius) : Math.max(rowRight, x + dotRadius);
			magLeft = (magLeft == undefined) ? (x - dotEdge) : Math.min(magLeft, x - dotEdge);
			magRight = (magRight == undefined) ? (x + dotEdge) : Math.max(magRight, x + dotEdge);

			var startX;
			if ( isFinite(startPct) ) {
				startX = dotEdge + (column * startPct / 2);
				// The band runs between the two ends of the span: the stop and
				// the start for an ordinary row, the two midnights for a day.
				var otherX = isDay ? (dotEdge + (column * pct / 2)) : x;
				var bandLeft = Math.min(startX, otherX);
				var bandRight = Math.max(startX, otherX);
				rowLeft = Math.min(rowLeft, bandLeft - (bandHeight / 2));
				rowRight = Math.max(rowRight, bandRight + (bandHeight / 2));
				ctx.save();
				ctx.globalAlpha = 0.3;
				ctx.lineCap = 'round';
				ctx.beginPath();
				ctx.moveTo(bandLeft, rowY);
				ctx.lineTo(bandRight, rowY);
				if (typeof jawnosTextureStroke == 'function') { jawnosTextureStroke(ctx, colour, darkTheme, bandHeight); }
				else { ctx.lineWidth = bandHeight; ctx.strokeStyle = colour; ctx.stroke(); }
				ctx.restore();
			}

			// the dot: halo, the appointment's own colour in a disc, and the
			// span's start cap. The pseudonym's icon fills the middle and the
			// dot's ink ring is stroked over its edge afterwards.
			timelineGlow(x, rowY, colour);
			ctx.save();
			if (halo) {
				ctx.strokeStyle = halo;
				ctx.lineWidth = dotHalo;
				ctx.beginPath();
				ctx.arc(x, rowY, dotRadius, 0, (Math.PI * 2));
				ctx.stroke();
			}
			if (typeof jawnosTextureFillCircle == 'function') { jawnosTextureFillCircle(ctx, x, rowY, dotRadius, colour, darkTheme); }
			else { ctx.fillStyle = colour; ctx.beginPath(); ctx.arc(x, rowY, dotRadius, 0, (Math.PI * 2)); ctx.fill(); }
			// the span's ends wear the same small mark, so both ends of the band
			// read as the timeline's own dots rather than two vocabularies. A day
			// has two midnights to cap; an ordinary row has only its stop.
			var capAt = function(capX) {
				if (capX == undefined) { return; }
				if (typeof jawnosTextureFillCircle == 'function') { jawnosTextureFillCircle(ctx, capX, rowY, 5, colour, darkTheme); }
				else { ctx.fillStyle = colour; ctx.beginPath(); ctx.arc(capX, rowY, 5, 0, (Math.PI * 2)); ctx.fill(); }
				ctx.strokeStyle = ink;
				ctx.lineWidth = 1.5;
				ctx.beginPath();
				ctx.arc(capX, rowY, 5, 0, (Math.PI * 2));
				ctx.stroke();
			};
			if (startX != undefined) { capAt(startX); }
			if (isDay && startX != undefined) { capAt(dotEdge + (column * pct / 2)); }
			ctx.restore();

			// the pseudonym's own icon, centred in the dot and filling it, then
			// the dot's ink ring over the icon's edge so it caps the icon's own
			// rim and leaves no light seam between the icon and the ring. It
			// draws when the image loads, so the ring is redrawn with it.
			// The row's own type: a day row's dot wears the calendar glyph, and the
			// other rows wear their start/stop/record pseudonym.
			var dotType = l['type'];
			pseudoGenerator(appts, dotType, x - (dotIcon / 2), rowY - (dotIcon / 2), dotIcon, dotIconClip, function(){
				ctx.strokeStyle = ink;
				ctx.lineWidth = dotRing;
				ctx.beginPath();
				ctx.arc(x, rowY, dotRadius, 0, (Math.PI * 2));
				ctx.stroke();
			});

			var labelX = x + dotEdge + 14;
			var labelEnd = labelX;
			var nameOnThisDot = false;
			if (isDay) {
				// A day names itself: the birthday's person, the holiday, or the
				// one-off event. The row still carries the app's colour and icon.
				var dayText = l['formatted_item'] || l['formatted_name'] || '';
				if (dayText) {
					ctx.font = "400 16px Arial";
					textPrinter.push({ text: dayText, x: labelX, y: rowY, font: "400 16px Arial" });
					labelEnd = labelX + ctx.measureText('' + dayText).width;
				}
				named = true;
			}
			else if (!named) {
				named = true;
				nameOnThisDot = true;
				ctx.font = "400 20px Arial";
				textPrinter.push({ text: l['formatted_name'], x: labelX, y: rowY, font: "400 20px Arial" });
				labelEnd = labelX + ctx.measureText('' + l['formatted_name']).width;
			}
			if (!isDay && (l['total'] || l['amount'])) {
				var amount = '$' + (l['total'] ? l['total'] : l['amount']);
				var amountX = nameOnThisDot ? labelEnd + 10 : labelX;
				textPrinter.push({ text: amount, x: amountX, y: rowY + 2, font: "400 14px Arial" });
				ctx.font = "400 14px Arial";
				labelEnd = amountX + ctx.measureText(amount).width;
			}
			rowRight = Math.max(rowRight, labelEnd);
			magRight = Math.max(magRight, labelEnd);
		});
		// the ghosts: what the habit predicts but nobody has made, on the row at the
		// place their moment works out to, faded, and pushed into nothing - a ghost
		// answers no press and adds nothing to the extent the row is measured by
		$.each(v.ghosts || [], function(g,gh) {
			if ( !gh || !isFinite(gh['timestamp']) ) { return true; }
			var gx = dotEdge + (column * ghostPct(gh) / 2);
			ctx.save();
			ctx.globalAlpha = 0.3;
			timelineGlow(gx, rowY, colour, 0.12);
			var gStartPct = parseFloat(gh[scope + '_start_percent']);
			if ( !isFinite(gStartPct) && gh['duration'] ) {
				gStartPct = (gh['timestamp'] - gh['duration'] - appts['__specs']['start']) / (appts['__specs']['timestamp'] - appts['__specs']['start']);
			}
			if ( isFinite(gStartPct) ) {
				gStartPct = Math.min(Math.max(gStartPct, 0), 2);
				var gStartX = dotEdge + (column * gStartPct / 2);
				ctx.lineCap = 'round';
				ctx.beginPath();
				ctx.moveTo(gStartX, rowY);
				ctx.lineTo(gx, rowY);
				if (typeof jawnosTextureStroke == 'function') { jawnosTextureStroke(ctx, colour, darkTheme, bandHeight); }
				else { ctx.lineWidth = bandHeight; ctx.strokeStyle = colour; ctx.stroke(); }
			}
			if (halo) {
				ctx.strokeStyle = halo;
				ctx.lineWidth = dotHalo;
				ctx.beginPath();
				ctx.arc(gx, rowY, dotRadius, 0, (Math.PI * 2));
				ctx.stroke();
			}
			if (typeof jawnosTextureFillCircle == 'function') { jawnosTextureFillCircle(ctx, gx, rowY, dotRadius, colour, darkTheme); }
			else { ctx.fillStyle = colour; ctx.beginPath(); ctx.arc(gx, rowY, dotRadius, 0, (Math.PI * 2)); ctx.fill(); }
			ctx.strokeStyle = ink;
			ctx.lineWidth = dotRing;
			ctx.beginPath();
			ctx.arc(gx, rowY, dotRadius, 0, (Math.PI * 2));
			ctx.stroke();
			ctx.restore();
		});
		// a row with nothing drawn has nothing to answer for
		if (rowLeft == undefined) { return true; }
		// the entry carries its own magnify box: the click answers over the whole
		// row, but only the compact item grows
		appPosition.push([rowLeft, rowY - dotRadius, rowRight, rowY + dotRadius, v, [magLeft, rowY - dotEdge, magRight, rowY + dotEdge]]);
	});

	$.each(textPrinter, function(i,t) {
		jawnosPrinterText(ctx, t.text, t.x, t.y, { font: t.font, colour: ink, halo: halo });
	});
}

// Icons are kept, not re-created per dot: a fresh Image for every draw made
// every reload wait for the icon all over again, so the dots landed first and
// the icons popped in a frame later - the flash. A kept image is already
// decoded and is drawn with the dots on every later pass; only the first time
// an icon appears does it wait for the network, once.
var pseudonymIcons = {};

// No two icon sets place the glyph the same way: the plated sets wrap it in a
// rounded square inset from the 512 viewBox, and the outline set draws it bare.
// That margin is transparent, so scaling the whole image to the dot would scale
// the empty space with it and leave the appointment's colour showing round the
// glyph. Measure the opaque pixels once per icon instead: the bounds to crop
// to, which is all the dot needs to fill itself with the icon's ink.
function iconInk(img) {
	var probe = 128;
	var canvas = document.createElement('canvas');
	canvas.width = canvas.height = probe;
	var probeCtx = canvas.getContext('2d');
	probeCtx.drawImage(img, 0, 0, probe, probe);
	var pixels;
	try { pixels = probeCtx.getImageData(0, 0, probe, probe).data; }
	catch (e) { return null; }
	var left = probe, top = probe, right = -1, bottom = -1;
	for (var y = 0; y < probe; y++) {
		for (var x = 0; x < probe; x++) {
			if (pixels[((y * probe) + x) * 4 + 3] > 4) {
				if (x < left) { left = x; }
				if (x > right) { right = x; }
				if (y < top) { top = y; }
				if (y > bottom) { bottom = y; }
			}
		}
	}
	if (right < left || bottom < top) { return null; }
	var kx = (img.naturalWidth || 512) / probe;
	var ky = (img.naturalHeight || 512) / probe;
	return { x: left * kx, y: top * ky, w: (right - left + 1) * kx, h: (bottom - top + 1) * ky };
}

function pseudoGenerator(appts,type,x,y,size,roundRadius,after) {
	var pseudonym = $.grep(appts['__specs']['pseudonyms'], function(n, i){ // just use arr
		return n['name'] == type;
	});

	if (pseudonym.length > 0) {
		size = size || 30;
		var src = pseudonym[0]['icon'];
		var icon = pseudonymIcons[src];
		if (!icon) {
			icon = pseudonymIcons[src] = { img: new Image, ready: 0, waiting: [] };
			icon.img.onload = function(){
				icon.ready = 1;
				icon.ink = iconInk(icon.img);
				$.each(icon.waiting, function(i,draw){ draw(); });
				icon.waiting = [];
			};
			icon.img.src = src;
		}
		var draw = function(){
			// a round radius fits or fills the ink inside the circle and clips
			// anything that still runs past it
			if (roundRadius) {
				ctx.save();
				ctx.beginPath();
				ctx.arc(x + (size / 2), y + (size / 2), roundRadius, 0, (Math.PI * 2));
				ctx.clip();
			}
			if (roundRadius && icon.ink) {
				// fill the dot with the ink: its longest side spans the circle's
				// own square, so a plate or a bare glyph reaches the edge all
				// round and no ring of the appointment colour is left between
				// the icon and the edge. The clip rounds whatever runs past the
				// circle (a plate's corners, a square glyph's).
				var scale = (roundRadius * 2) / Math.max(icon.ink.w, icon.ink.h);
				var w = icon.ink.w * scale;
				var h = icon.ink.h * scale;
				ctx.drawImage(icon.img, icon.ink.x, icon.ink.y, icon.ink.w, icon.ink.h,
					x + ((size - w) / 2), y + ((size - h) / 2), w, h);
			}
			else {
				ctx.drawImage(icon.img, x, y, size, size);
			}
			if (roundRadius) { ctx.restore(); }
			// a caller may need to lay something over the icon's edge; the
			// timeline strokes the dot's ink ring here so it caps the icon's
			// own rim instead of leaving a light seam inside it
			if (after) { after(); }
		};
		if (icon.ready) {
			draw();
		}
		else {
			icon.waiting.push(draw);
		}
	}
}

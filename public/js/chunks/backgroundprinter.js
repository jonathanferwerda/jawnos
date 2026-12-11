// The page backdrop: the user's picture, scaled to cover the canvas and
// centred (overflow is cropped, the way a wallpaper should crop), with a
// header + clothesline fallback when there is no picture to show.
//
// A picture arrives two ways. The Display app's pick is `__specs.wallpaper`: a
// landscape still (a static asset URL) or one house background (a /file_open
// entry), with plain meaning the theme's own paint. Older payloads still carry
// `__specs.backgrounds` and a random `__specs.background`, which is the house
// path this file has always drawn.
//
// This file is the second half of the swappable displaypaint chunk; the shared
// header, press and resize watch live in printer_common.js beside it. Core and
// other chunks reach backgroundPrinter through the %manager_app_entry stub until
// the chunk mounts.

var currentBackground;
function backgroundPrinter(appts,respons) {
	canvas = document.getElementById('background');
	var ctx = canvas.getContext('2d');
	var specs = appts['__specs'] || {};
	// A press on a Display tile paints at once, but an appointment poll already
	// in flight carries the old pick and would undo it. Hold the just-pressed
	// value for a few seconds; clear the hold as soon as the server agrees.
	var hold = (typeof window !== 'undefined') ? window.displayWallpaperHold : null;
	if (hold && hold.pick && Date.now() < hold.until) {
		var incoming = specs.wallpaper ? specs.wallpaper['value'] : '';
		if (incoming !== hold.value) {
			// Write the held pick into the payload itself, not just a local copy:
			// a full poll that lands while the hold is on would otherwise replace
			// the payload with the old picture, and the next timeline pan (or the
			// hold's expiry) would paint it back.
			specs.wallpaper = hold.pick;
			if (appts && appts['__specs']) { appts['__specs']['wallpaper'] = hold.pick; }
		}
		else { window.displayWallpaperHold = null; }
	}
	var source = backgroundSource(specs);

	// the canvas has to be on screen before it can be measured - a hidden
	// canvas measures 0 wide, and a 0 wide canvas never shows the picture
	$('#background').show();

	// plain: clear the backdrop so the desk's own paint (under it) shows, and
	// forget the last picture so a switch back to one draws fresh pixels
	if (source && source.kind == 'plain') {
		currentBackground = '';
		backgroundCanvasSize(canvas, false);
		ctx.clearRect(0, 0, canvas.width, canvas.height);
		return;
	}

	if (!(source && source.url)) {
		currentBackground = '';
		backgroundFallback(ctx, appts, respons, canvas);
		return;
	}

	// A picture is drawn at the screen's real resolution: the CSS box is
	// measured in CSS pixels and the backing store is that box times
	// devicePixelRatio, so a high-DPI phone never stretches a CSS-pixel bitmap
	// (a vector wallpaper is likewise rasterized at the real size, where before
	// the browser upscaled it). The key names the pixels we want and is checked
	// BEFORE any resize: assigning width/height clears the store, and a
	// same-picture poll - or a picture whose fallback is already drawn - must
	// leave the pixels alone. Only the size that really moved is assigned.
	var width = $('#background').width();
	var height = $(window).height();
	var dpr = backgroundPixelRatio();
	var key = source.url + ':' + Math.round(width * dpr) + 'x' + Math.round(height * dpr);
	// same picture at the same size? leave the pixels alone
	if (currentBackground == key) { return; }
	currentBackground = key;

	backgroundCanvasSize(canvas, true);

	var opacity = (source.opacity != null && source.opacity !== '')
		? source.opacity : localStorage.getItem('background_images_opacity');
	$('#background').css({ 'opacity': opacity });
	var img = new Image;
	img.onload = function(){
		// A landscape still carries no stored dimensions; the image's own
		// natural size is what a cover-fit needs, so hand that over.
		var info = source.info;
		if (!info || !info['width'] || !info['height']) {
			info = { width: img.naturalWidth || img.width, height: img.naturalHeight || img.height };
		}
		backgroundDraw(ctx, img, info, canvas);
	};
	// if the file cannot be fetched, the page still gets its backdrop
	img.onerror = function(){
		backgroundFallback(ctx, appts, respons, canvas);
	};
	img.src = source.url;
}

// The screen's pixel ratio, never less than one. A device can report 0 in an
// odd webview; the backdrop must still measure and draw.
function backgroundPixelRatio() {
	var dpr = (typeof window !== 'undefined' && window.devicePixelRatio) || 1;
	return (dpr > 0) ? dpr : 1;
}

// Size the backdrop canvas. A picture asks for device pixels so it is crisp on
// a high-DPI screen; the header/rail fallback asks for CSS pixels because it
// paints in CSS units. The CSS box is measured as always, and its height is
// pinned inline: the height attribute is also the element's intrinsic CSS
// height, so a DPR-scaled backing store would otherwise double the page. Only a
// real size change is assigned - width/height assignment clears the store.
function backgroundCanvasSize(canvas, device_pixels) {
	var width = $('#background').width();
	var height = $(window).height();
	var scale = device_pixels ? backgroundPixelRatio() : 1;
	var backing_width = Math.round(width * scale);
	var backing_height = Math.round(height * scale);
	if (canvas.width != backing_width) { canvas.width = backing_width; }
	if (canvas.height != backing_height) { canvas.height = backing_height; }
	if (canvas.style && canvas.style.height !== (height + 'px')) { canvas.style.height = height + 'px'; }
}

// Turn the server's pick into what this file draws. A landscape is a static
// asset URL; a house entry is a /file_open path built from its stored file.
function backgroundSource(specs) {
	var wallpaper = specs['wallpaper'];
	if (wallpaper && wallpaper['kind']) {
		if (wallpaper['kind'] == 'plain') { return { kind: 'plain' }; }
		if (wallpaper['kind'] == 'landscape' && wallpaper['url']) {
			return { kind: 'landscape', url: wallpaper['url'], opacity: wallpaper['opacity'], info: wallpaper['info'] };
		}
		if (wallpaper['kind'] == 'house') {
			var house = backgroundHouseSource(wallpaper['house']);
			if (house) { house.opacity = wallpaper['opacity']; }
			return house;
		}
		return null;
	}
	// legacy payload: a random house background
	return backgroundHouseSource(specs['background']);
}

function backgroundHouseSource(background) {
	if (!background || !background['f']) { return null; }
	return {
		kind: 'house',
		url: '/file_open?file=' + background['f'] + '&app=' + background['app'] + '&timestamp=' + background['server_time'],
		info: background['info']
	};
}

// Cover-fit: scale by whichever axis needs the most, centre the overflow.
// No stored dimensions? use the image's natural size, or stretch if even that
// is unavailable rather than draw nothing.
function backgroundDraw(ctx, img, info, canvas) {
	var cw = canvas.width;
	var ch = canvas.height;
	var w = info ? info['width'] : 0;
	var h = info ? info['height'] : 0;
	if (!w || !h) {
		w = img.naturalWidth || img.width || 0;
		h = img.naturalHeight || img.height || 0;
	}
	ctx.save();
	ctx.imageSmoothingEnabled = true;
	ctx.imageSmoothingQuality = 'high';
	ctx.clearRect(0, 0, cw, ch);
	if (!w || !h) {
		ctx.drawImage(img, 0, 0, cw, ch);
	}
	else {
		var scale = Math.max(cw / w, ch / h);
		var dw = w * scale;
		var dh = h * scale;
		ctx.drawImage(img, (cw - dw) / 2, (ch - dh) / 2, dw, dh);
	}
	ctx.restore();
}

function backgroundFallback(ctx, appts, respons, canvas) {
	canvas = canvas || document.getElementById('background');
	// the fallback paints the header and rail in CSS units
	backgroundCanvasSize(canvas, false);
	headerPrinter(ctx, appts, 'background');
	clotheslineHanger(respons ? respons.clothesline : undefined);
}

// ---- the swappable factory -------------------------------------------------
// This painter and printer_common's header, press and resize watch are one
// classic chunk, so they register one factory. mount() binds the .background
// handlers through the host's tracked ctx and reattaches the resize watch to any
// chart a previous instance left behind; destroy() clears the debounce timer and
// drops the ctx reference. A `chunks` refresh can then run the new script
// without doubling a handler or losing a chart's redraw.
//
// The guard keeps the file runnable on its own (t/736 evals just this file in a
// fake DOM), where there is no chunk host to register with.
if (typeof jawnosChunkRegister === 'function') {
	jawnosChunkRegister('displaypaint', {
		mount: function (root, ctx, props, state) {
			jawnos_canvas_ctx = ctx;
			if (state && typeof state === 'object' && state.background !== undefined) {
				currentBackground = state.background;
			}
			jawnosCanvasRestore(ctx, state);
			printerBackgroundBind(ctx);
			return {
				getState: function () {
					return { charts: jawnosCanvasCharts, background: currentBackground };
				},
				destroy: function () {
					if (jawnosCanvasResizeTimer) { clearTimeout(jawnosCanvasResizeTimer); jawnosCanvasResizeTimer = 0; }
					jawnos_canvas_ctx = null;
				}
			};
		}
	});
}

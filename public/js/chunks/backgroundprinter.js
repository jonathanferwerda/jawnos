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
// The last payload the painter ran with, so backgroundPrinterRefresh can
// repaint the identical picture (the circle-to-look search uses it to put
// the wallpaper back if the wait hid or cleared the canvas).
var backgroundLastAppts, backgroundLastRespons;
// The last payload that actually carried a picture. A poll during a long
// circle-to-look wait can land with no wallpaper in it and overwrite the
// generic last payload; the refresh must still repaint the picture, so it
// is remembered on its own.
var backgroundLastPictureAppts, backgroundLastPictureRespons;

// The tone of the picture on the backdrop: 'light' or 'dark'. Canvas text over a
// picture cannot trust the theme's ink (a dark scheme's near-white ink vanishes
// on a pale photo, a light scheme's black on a night sky), so the printers ask
// this to choose a contrasting face. A server pick that names its tone is used
// as-is; a picture that does not is sampled once and remembered per URL.
var jawnosWallpaperTone = (typeof window !== 'undefined' && window.jawnosWallpaperTone) || '';
var jawnosWallpaperToneCache = {};
function backgroundToneSet(tone) {
	tone = (tone === 'dark') ? 'dark' : ((tone === 'light') ? 'light' : '');
	if (tone === jawnosWallpaperTone) { return; }
	jawnosWallpaperTone = tone;
	try { if (typeof window !== 'undefined') { window.jawnosWallpaperTone = tone; } } catch (e) {}
	try {
		if (typeof document !== 'undefined' && document.body && document.body.setAttribute) {
			document.body.setAttribute('data-wallpaper-tone', tone);
		}
	} catch (e) {}
}
// The pick's own answer, when it carries one; plain/fallback clears it so the
// theme's ink is in charge; a picture with no named tone keeps whatever this URL
// sampled last.
function backgroundToneApply(source) {
	if (!source || source.kind === 'plain' || !source.url) {
		backgroundToneSet('');
		return;
	}
	if (source.tone === 'light' || source.tone === 'dark') {
		backgroundToneSet(source.tone);
		return;
	}
	if (source.url && Object.prototype.hasOwnProperty.call(jawnosWallpaperToneCache, source.url)) {
		backgroundToneSet(jawnosWallpaperToneCache[source.url]);
	}
}
// A picture the pick did not label: read a 16x16 thumbnail's mean luminance.
// Same-origin art only, so the canvas stays untainted; anything that fails
// leaves the tone unknown and the theme's ink in charge.
function backgroundToneProbe(source, img) {
	if (!source || source.tone === 'light' || source.tone === 'dark') { return; }
	var url = source.url || '';
	if (!url || Object.prototype.hasOwnProperty.call(jawnosWallpaperToneCache, url)) { return; }
	try {
		if (typeof document === 'undefined' || typeof document.createElement !== 'function') { return; }
		var probe = document.createElement('canvas');
		probe.width = 16; probe.height = 16;
		var pctx = probe.getContext('2d');
		if (!pctx || typeof pctx.drawImage !== 'function' || typeof pctx.getImageData !== 'function') { return; }
		pctx.drawImage(img, 0, 0, 16, 16);
		var data = pctx.getImageData(0, 0, 16, 16).data;
		var lum = 0, seen = 0;
		for (var i = 0; i + 3 < data.length; i += 4) {
			if (data[i + 3] < 16) { continue; }
			lum += (0.2126 * data[i] + 0.7152 * data[i + 1] + 0.0722 * data[i + 2]) / 255;
			seen++;
		}
		if (!seen) { return; }
		var tone = (lum / seen) < 0.5 ? 'dark' : 'light';
		jawnosWallpaperToneCache[url] = tone;
		backgroundToneSet(tone);
	} catch (e) {}
}

/* The backdrop canvas belongs to the body, not to #everything (its
   grandparent) and not to #browser: either container being hidden or
   restyled must not take the wallpaper with it. Move it to the top level
   once, ahead of #everything, on first paint. */
function backgroundCanvasTopLevel(canvas) {
	try {
		if (!canvas || !document.body || canvas.parentNode === document.body) { return; }
		if (typeof document.body.insertBefore === 'function') {
			var host = document.getElementById('everything');
			if (host && host.parentNode === document.body) {
				document.body.insertBefore(canvas, host);
				return;
			}
		}
		if (typeof document.body.appendChild === 'function') { document.body.appendChild(canvas); }
	} catch (e) {}
}

/* Self-healing: a poll can hide #background or clear its backing store
   after the last repaint, and nothing would bring the picture back until
   reload. While a picture is remembered, check every 30 s that the canvas is
   shown, top-level and sized, and repaint it if not. The pixel sample below
   forces a full-canvas readback on a GPU-backed canvas, so it is not a 5 s
   check; a hidden page skips it, and focus/visibility resumes with one from
   universal.js jawn_rest_change. */
var backgroundWatchdogTimer = null;
// The JawnOS compositor paints the desktop background when it owns the
// backdrop (window.JawnDesktop.hostBackdrop). The page then keeps the tone/ink
// helpers running but leaves its full-screen #background canvas empty so the
// compositor's background layer shows through.
function backgroundHostOwns() {
	return !!(typeof window !== 'undefined' && window.JawnDesktop && window.JawnDesktop.hostBackdrop);
}
function backgroundHostApply() {
	var on = backgroundHostOwns();
	try {
		if (typeof document !== 'undefined') {
			if (document.documentElement && document.documentElement.classList) {
				if (on) { document.documentElement.classList.add('host_backdrop'); }
				else { document.documentElement.classList.remove('host_backdrop'); }
			}
			if (document.body && document.body.classList) {
				if (on) { document.body.classList.add('host_backdrop'); }
				else { document.body.classList.remove('host_backdrop'); }
			}
		}
	} catch (e) {}
	return on;
}
function backgroundHostTone(source) {
	backgroundToneApply(source);
	if (!source || source.kind === 'plain' || !source.url) { return; }
	if (source.tone === 'light' || source.tone === 'dark') { return; }
	if (Object.prototype.hasOwnProperty.call(jawnosWallpaperToneCache, source.url)) { return; }
	if (typeof Image !== 'function') { return; }
	try {
		var img = new Image();
		img.onload = function () { backgroundToneProbe(source, img); };
		img.src = source.url;
	} catch (e) {}
}

function backgroundWatchdog() {
	try {
		if (backgroundHostOwns()) { return; }
		if (!backgroundLastPictureAppts) { return; }
		if (typeof document !== 'undefined' && document.hidden) { return; }
		var canvas = document.getElementById('background');
		if (!canvas) { return; }
		var lost = !canvas.width || !canvas.height;
		if (typeof window !== 'undefined' && window.getComputedStyle && canvas.parentNode) {
			var style = window.getComputedStyle(canvas);
			if (style && (style.display === 'none' || style.visibility === 'hidden')) { lost = true; }
		}
		if (!lost && canvas.parentNode !== document.body) { lost = true; }
		/* Blank pixels are invisible to every DOM check: a snapshot draw or
		   a layer-type switch in the host WebView can clear the backing
		   store at full size. Sample a few points; all-transparent (where
		   a picture was) counts as lost. A tainted canvas throws and is
		   left alone. */
		if (!lost && canvas.width > 4 && canvas.height > 4 && canvas.getContext) {
			try {
				var ctx = canvas.getContext('2d');
				var pts = [[canvas.width >> 1, canvas.height >> 1], [5, 5],
					[canvas.width - 5, canvas.height - 5]];
				var blank = true;
				for (var pi = 0; pi < pts.length; pi++) {
					if (ctx.getImageData(pts[pi][0], pts[pi][1], 1, 1).data[3] !== 0) { blank = false; break; }
				}
				if (blank) { lost = true; }
			} catch (e) {}
		}
		if (lost) { backgroundPrinterRefresh(); }
	} catch (e) {}
}
function backgroundWatchdogStart() {
	if (backgroundWatchdogTimer || typeof setInterval !== 'function') { return; }
	backgroundWatchdogTimer = setInterval(backgroundWatchdog, 30000);
}

// A compact key for the fallback paint (header clock and rail over no picture):
// the moment, the clothes, the theme and the canvas box. An unchanged poll must
// not clear or redraw the whole backdrop for the same pixels.
function backgroundFallbackKey(appts, respons) {
	var specs = (appts && appts['__specs']) || {};
	var clothes = (respons && respons['clothesline']) || [];
	var clothes_key = [];
	for (var i = 0; i < clothes.length; i++) {
		var c = clothes[i];
		if (!c) { continue; }
		clothes_key.push(c['formatted_name'] || '', c['app'] || '', c['colour'] || '',
			c['dark_colour'] || '', c['head'] ? '1' : '0', c['wave'] == undefined ? '' : c['wave']);
	}
	return ['fallback', specs['timestamp'] || '', specs['time_machine_stationary'] || '',
		$('#background').width(), $(window).height(),
		typeof headerHeight != 'undefined' ? headerHeight : 0,
		typeof clothesLineHeight != 'undefined' ? clothesLineHeight : 0,
		typeof clotheslineEnabled != 'undefined' && clotheslineEnabled ? 1 : 0,
		(typeof jawnosPrinterInk == 'function') ? jawnosPrinterInk() : '',
		(typeof jawnosPrinterLine == 'function') ? jawnosPrinterLine() : '',
		(typeof jawnosPrinterHalo == 'function') ? jawnosPrinterHalo() : '',
		typeof jawnos_clock_format != 'undefined' ? jawnos_clock_format : '',
		typeof jawnos_clock_timezone != 'undefined' ? jawnos_clock_timezone : '',
		clothes_key.join('\u0001')].join('|');
}

function backgroundPrinter(appts,respons) {
	backgroundLastAppts = appts; backgroundLastRespons = respons;
	canvas = document.getElementById('background');
	backgroundCanvasTopLevel(canvas);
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
	if (backgroundHostApply()) {
		backgroundHostTone(source);
		var host_canvas = document.getElementById('background');
		if (host_canvas) {
			if (host_canvas.width || host_canvas.height) { host_canvas.width = 0; host_canvas.height = 0; }
			if (host_canvas.style && host_canvas.style.height) { host_canvas.style.height = ''; }
			try { $('#background').hide(); } catch (e) {}
		}
		currentBackground = 'host';
		return;
	}
	if (source && source.url) {
		backgroundLastPictureAppts = appts;
		backgroundLastPictureRespons = respons;
		backgroundWatchdogStart();
	}
	// Publish the backdrop's light/dark tone before anything measures or draws, so
	// the printers (which run before this file on a full pass) and the next pass
	// can take a face that reads on the picture.
	backgroundToneApply(source);

	// the canvas has to be on screen before it can be measured - a hidden
	// canvas measures 0 wide, and a 0 wide canvas never shows the picture
	$('#background').show();

	// plain: drop the backdrop's pixels so the desk's own paint (under it) shows,
	// and forget the last picture so a switch back to one draws fresh pixels.
	// A plain backdrop holds no pixels: release the full-screen backing store
	// once instead of clearing it on every poll; a picture restores it.
	if (source && source.kind == 'plain') {
		backgroundLastPictureAppts = null;
		backgroundLastPictureRespons = null;
		if (currentBackground == 'plain' && !canvas.width && !canvas.height) { return; }
		currentBackground = 'plain';
		if (canvas.width || canvas.height) { canvas.width = 0; canvas.height = 0; }
		if (canvas.style && canvas.style.height) { canvas.style.height = ''; }
		return;
	}

	if (!(source && source.url)) {
		var fallback_key = backgroundFallbackKey(appts, respons);
		var fallback_width = $('#background').width();
		var fallback_height = $(window).height();
		if (currentBackground == fallback_key
			&& canvas.width == fallback_width && canvas.height == fallback_height) { return; }
		currentBackground = fallback_key;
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
	// same picture at the same size? leave the pixels alone - unless the
	// backing store no longer matches it (cleared or resized away), which
	// the guard alone would leave blank until the pick changes
	if (currentBackground == key
		&& canvas.width == Math.round(width * dpr) && canvas.height == Math.round(height * dpr)) { return; }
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
		// A pick that named no tone is classified from its own pixels now, so the
		// next pass (a second away on a shuffle) paints text that reads on it.
		backgroundToneProbe(source, img);
	};
	// if the file cannot be fetched, the page still gets its backdrop
	img.onerror = function(){
		backgroundFallback(ctx, appts, respons, canvas);
	};
	img.src = source.url;
}

// Repaint the last picture from scratch: show the canvas and drop the
// same-picture guard so the pixels are drawn again. False when nothing
// has been painted yet.
function backgroundPrinterRefresh() {
	if (backgroundHostOwns()) { backgroundHostApply(); return false; }
	var appts = backgroundLastPictureAppts || backgroundLastAppts;
	if (!appts) { return false; }
	currentBackground = '';
	$('#background').show();
	if (backgroundLastPictureAppts) {
		// A poll that hid the canvas did so because the background_images
		// toggle read off; restoring it keeps the next poll from hiding
		// the picture again straight after this repaint.
		try { localStorage.setItem('background_images', 'on'); } catch (e) {}
	}
	backgroundPrinter(appts, backgroundLastPictureAppts ? backgroundLastPictureRespons : backgroundLastRespons);
	$('#background').show();
	return true;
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
			return { kind: 'landscape', url: wallpaper['url'], opacity: wallpaper['opacity'], info: wallpaper['info'], tone: wallpaper['tone'] };
		}
		if (wallpaper['kind'] == 'house') {
			var house = backgroundHouseSource(wallpaper['house']);
			if (house) {
				house.opacity = wallpaper['opacity'];
				house.tone = wallpaper['tone'] || (wallpaper['house'] && wallpaper['house']['tone']) || '';
			}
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
					if (backgroundWatchdogTimer && typeof clearInterval === 'function') { clearInterval(backgroundWatchdogTimer); backgroundWatchdogTimer = null; }
					jawnos_canvas_ctx = null;
				}
			};
		}
	});
}

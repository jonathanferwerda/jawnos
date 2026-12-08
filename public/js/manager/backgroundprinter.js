// The page backdrop: the user's picture, scaled to cover the canvas and
// centred (overflow is cropped, the way a wallpaper should crop), with a
// header + clothesline fallback when there is no picture to show.
//
// A picture arrives two ways. The Display app's pick is `__specs.wallpaper`: a
// landscape still (a static asset URL) or one house background (a /file_open
// entry), with plain meaning the theme's own paint. Older payloads still carry
// `__specs.backgrounds` and a random `__specs.background`, which is the house
// path this file has always drawn.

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
		if (incoming !== hold.value) { specs = { wallpaper: hold.pick }; }
		else { window.displayWallpaperHold = null; }
	}
	var source = backgroundSource(specs);

	// the canvas has to be on screen before it can be measured - a hidden
	// canvas measures 0 wide, and a 0 wide canvas never shows the picture
	$('#background').show();
	var width = $('#background').width();
	var height = $(window).height();
	// Assigning width/height clears the backing store even when the number is
	// unchanged, so only do it when the size really moved. The same-picture
	// check below must see the previous pixels intact; resizing first blanked
	// the backdrop and then returned without redrawing.
	if (canvas.width != width) { canvas.width = width; }
	if (canvas.height != height) { canvas.height = height; }

	// plain: clear the backdrop so the desk's own paint (under it) shows, and
	// forget the last picture so a switch back to one draws fresh pixels
	if (source && source.kind == 'plain') {
		currentBackground = '';
		ctx.clearRect(0, 0, canvas.width, canvas.height);
		return;
	}

	var key = source && source.url ? (source.url + ':' + width + 'x' + height) : '';
	if (source && source.url) {
		// same picture at the same size? leave the pixels alone
		if (currentBackground == key) { return; }
		currentBackground = key;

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
	else {
		backgroundFallback(ctx, appts, respons, canvas);
	}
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
	canvas.width = $('#background').width();
	canvas.height = $(window).height();
	headerPrinter(ctx, appts, 'background');
	clotheslineHanger(respons ? respons.clothesline : undefined);
}

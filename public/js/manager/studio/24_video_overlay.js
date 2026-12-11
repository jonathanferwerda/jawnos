// A part loaded alone by a focused harness has no studio.js window helpers.
// Fall back to the document so one window still works; in the bundle studio.js
// defines the window-scoped versions before any part runs.
if (typeof studioDom !== 'function') { var studioDom = function (selector) { return $(selector); }; }
if (typeof studioEl !== 'function') { var studioEl = function (id) { return document.getElementById(id); }; }

// ---- video overlay ----------------------------------------------------------
// The Video panel's text, icon and Marker overlay. The controls are built here
// into the empty #studio_video_overlay container, so the markup stays empty.
//
// The overlay is client-side until the engine accepts it as a full-frame PNG:
// while directing, it paints on the engine preview canvas; once the manager has
// converted the PNG and the engine's server-side composite has it, the preview
// stops painting it here so the picture is not doubled. With no engine, or when
// the engine refuses the image, the client-side drawing is the fallback.
//
// 21_video_engine.js calls studioVideoEngineDrawOverlay(ctx, width, height)
// after putImageData on every frame, so this part reads the controls on every
// call: an edit appears on the next frame and is rasterised for the server on a
// short debounce.

var studioVideoOverlayIconChoices = [
	{ path: '/images/make believe/camera.png', label: 'Camera' },
	{ path: '/images/make believe/monitor.png', label: 'Monitor' },
	{ path: '/images/studio/green screen.png', label: 'Green screen' },
	{ path: '/images/studio/repeat.png', label: 'Loop' },
	{ path: '/images/studio/metronome.png', label: 'Metronome' }
];

// A short, safe list. A value that is not on it falls back to plain sans-serif,
// so a stray value can never name an exotic or missing family.
var studioVideoOverlayFonts = [
	'sans-serif',
	'Arial, sans-serif',
	'Helvetica, sans-serif',
	'Verdana, sans-serif',
	'Trebuchet MS, sans-serif',
	'Tahoma, sans-serif'
];

var studioVideoOverlayIconCache = {};
var studioVideoOverlayMarkerImage = null;
var studioVideoOverlayMarkerSource = '';

// The server-side copy of the overlay. `ServerActive` says the engine has
// accepted the last PNG and the preview must not draw it again. The width and
// height are the full-frame raster size, and the signature stops a debounce
// from sending an unchanged picture. All of it lives for one preview.
var studioVideoOverlayServerActive = false;
var studioVideoOverlayWidth = 0;
var studioVideoOverlayHeight = 0;
var studioVideoOverlaySentSignature = '';
var studioVideoOverlaySendTimer = null;

function studioVideoOverlayT(text) {
	return (typeof jawnosT === 'function') ? jawnosT(text) : text;
}

function studioVideoOverlayElement(id) {
	return (typeof document !== 'undefined' && document && document.getElementById)
		? document.getElementById(id) : null;
}

function studioVideoOverlayValue(id, fallback) {
	var el = studioVideoOverlayElement(id);
	if (!el || el.value === undefined || el.value === null || el.value === '') { return fallback; }
	return String(el.value);
}

function studioVideoOverlayNumber(id, fallback, min, max) {
	var n = parseFloat(studioVideoOverlayValue(id, ''));
	if (!isFinite(n)) { n = fallback; }
	if (n < min) { n = min; }
	if (n > max) { n = max; }
	return n;
}

function studioVideoOverlayFont(value) {
	for (var i = 0; i < studioVideoOverlayFonts.length; i++) {
		if (studioVideoOverlayFonts[i] === value) { return value; }
	}
	return 'sans-serif';
}

function studioVideoOverlayColour(value) {
	return /^#[0-9a-f]{6}$/i.test(String(value || '')) ? String(value) : '#ffffff';
}

// Every value is read from its control on each call; nothing is cached except
// the two images, which have to be loaded before they can be drawn.
function studioVideoOverlayValues() {
	return {
		text: studioVideoOverlayValue('studio_overlay_text', ''),
		textSize: studioVideoOverlayNumber('studio_overlay_text_size', 36, 4, 512),
		textColour: studioVideoOverlayColour(studioVideoOverlayValue('studio_overlay_text_colour', '#ffffff')),
		textFont: studioVideoOverlayFont(studioVideoOverlayValue('studio_overlay_text_font', 'sans-serif')),
		textX: studioVideoOverlayNumber('studio_overlay_text_x', 8, 0, 100),
		textY: studioVideoOverlayNumber('studio_overlay_text_y', 90, 0, 100),
		textOpacity: studioVideoOverlayNumber('studio_overlay_text_opacity', 1, 0, 1),
		icon: studioVideoOverlayValue('studio_overlay_icon', ''),
		iconSize: studioVideoOverlayNumber('studio_overlay_icon_size', 64, 8, 1024),
		iconX: studioVideoOverlayNumber('studio_overlay_icon_x', 88, 0, 100),
		iconY: studioVideoOverlayNumber('studio_overlay_icon_y', 12, 0, 100),
		iconOpacity: studioVideoOverlayNumber('studio_overlay_icon_opacity', 1, 0, 1),
		markerX: studioVideoOverlayNumber('studio_overlay_marker_x', 50, 0, 100),
		markerY: studioVideoOverlayNumber('studio_overlay_marker_y', 50, 0, 100),
		markerSize: studioVideoOverlayNumber('studio_overlay_marker_size', 40, 1, 100),
		markerOpacity: studioVideoOverlayNumber('studio_overlay_marker_opacity', 1, 0, 1)
	};
}

// Black under light text and white under dark text, so the outline reads over
// any frame without a second colour control.
function studioVideoOverlayContrast(colour) {
	var hex = studioVideoOverlayColour(colour).slice(1);
	var r = parseInt(hex.substr(0, 2), 16);
	var g = parseInt(hex.substr(2, 2), 16);
	var b = parseInt(hex.substr(4, 2), 16);
	var luma = 0.2126 * r + 0.7152 * g + 0.0722 * b;
	return luma > 140 ? '#000000' : '#ffffff';
}

function studioVideoOverlayDrawable(image) {
	if (!image) { return false; }
	if (image.complete === false) { return false; }
	return !!(image.naturalWidth || image.width);
}

function studioVideoOverlayFit(image, size) {
	var w = (image && (image.naturalWidth || image.width)) || 0;
	var h = (image && (image.naturalHeight || image.height)) || 0;
	if (!w || !h) { return { w: size, h: size }; }
	var scale = size / Math.max(w, h);
	return { w: Math.max(1, Math.round(w * scale)), h: Math.max(1, Math.round(h * scale)) };
}

// Icons are cached and loaded in the background. A path that has not loaded
// yet (or has failed) yields null, and the frame simply draws no icon.
function studioVideoOverlayIcon(path) {
	path = String(path || '');
	if (!path) { return null; }
	var entry = studioVideoOverlayIconCache[path];
	if (!entry) {
		entry = { image: null, ready: false };
		try {
			var image = new Image();
			entry.image = image;
			image.onload = function () { entry.ready = true; studioVideoOverlaySchedule(); };
			image.onerror = function () { entry.ready = false; };
			image.src = path;
		}
		catch (e) { entry.ready = false; }
		studioVideoOverlayIconCache[path] = entry;
	}
	return entry.ready ? entry.image : null;
}

// The overlay picture itself: text, icon and Marker at their controls. Both the
// preview canvas and the offscreen full-frame raster call this, so the server
// sees exactly what the person sees.
function studioVideoOverlayPaint(ctx, width, height, values) {
	if (!ctx || !(width > 0) || !(height > 0)) { return; }
	values = values || studioVideoOverlayValues();
	ctx.save();
	try {
		if (values.text && String(values.text).trim()) {
			var size = values.textSize;
			ctx.globalAlpha = values.textOpacity;
			ctx.font = Math.round(size) + 'px ' + values.textFont;
			ctx.textBaseline = 'alphabetic';
			ctx.textAlign = 'left';
			ctx.lineJoin = 'round';
			ctx.lineWidth = Math.max(2, Math.round(size / 10));
			ctx.strokeStyle = studioVideoOverlayContrast(values.textColour);
			ctx.fillStyle = values.textColour;
			var tx = width * values.textX / 100;
			var ty = height * values.textY / 100;
			ctx.strokeText(values.text, tx, ty);
			ctx.fillText(values.text, tx, ty);
		}
		if (values.icon) {
			var icon = studioVideoOverlayIcon(values.icon);
			if (studioVideoOverlayDrawable(icon)) {
				var box = studioVideoOverlayFit(icon, values.iconSize);
				ctx.globalAlpha = values.iconOpacity;
				ctx.drawImage(icon,
					width * values.iconX / 100 - box.w / 2,
					height * values.iconY / 100 - box.h / 2,
					box.w, box.h);
			}
		}
		if (studioVideoOverlayDrawable(studioVideoOverlayMarkerImage)) {
			var marker = studioVideoOverlayMarkerImage;
			var markerW = width * values.markerSize / 100;
			var sourceW = marker.naturalWidth || marker.width || 1;
			var sourceH = marker.naturalHeight || marker.height || 1;
			var markerH = markerW * sourceH / sourceW;
			ctx.globalAlpha = values.markerOpacity;
			ctx.drawImage(marker,
				width * values.markerX / 100 - markerW / 2,
				height * values.markerY / 100 - markerH / 2,
				markerW, markerH);
		}
	}
	catch (e) {}
	finally { ctx.restore(); }
}

function studioVideoOverlayContent(values) {
	values = values || studioVideoOverlayValues();
	if (values.text && String(values.text).trim()) { return true; }
	if (values.icon) { return true; }
	return studioVideoOverlayDrawable(studioVideoOverlayMarkerImage);
}

// Everything that changes the picture, so a debounce can skip an unchanged one.
function studioVideoOverlaySignature(width, height, values) {
	if (!studioVideoOverlayContent(values)) { return 'clear|' + width + '|' + height; }
	var icon = values.icon ? studioVideoOverlayIcon(values.icon) : null;
	var parts = [
		width, height,
		values.text, values.textSize, values.textColour, values.textFont,
		values.textX, values.textY, values.textOpacity,
		values.icon, values.iconSize, values.iconX, values.iconY, values.iconOpacity,
		values.markerX, values.markerY, values.markerSize, values.markerOpacity,
		studioVideoOverlayMarkerSource,
		studioVideoOverlayDrawable(studioVideoOverlayMarkerImage) ? '1' : '0',
		icon ? '1' : '0'
	];
	return (typeof JSON !== 'undefined' && JSON.stringify) ? JSON.stringify(parts) : parts.join('|');
}

function studioVideoOverlayCanSend() {
	return typeof studioVideoEngineOverlay === 'function'
		&& typeof studioVideoEngineRunning !== 'undefined'
		&& studioVideoEngineRunning;
}

// A transparent full-frame PNG the size of the last video frame. The engine
// composites it at 0,0, so this raster is the final picture's overlay layer.
function studioVideoOverlayRasterize(width, height, values) {
	if (typeof document === 'undefined' || !document || !document.createElement) { return ''; }
	var canvas = null;
	try { canvas = document.createElement('canvas'); } catch (e) { canvas = null; }
	if (!canvas || !canvas.getContext || typeof canvas.toDataURL !== 'function') { return ''; }
	canvas.width = Math.max(1, Math.round(width));
	canvas.height = Math.max(1, Math.round(height));
	var ctx = canvas.getContext('2d');
	if (!ctx) { return ''; }
	try { if (ctx.clearRect) { ctx.clearRect(0, 0, canvas.width, canvas.height); } } catch (e) {}
	studioVideoOverlayPaint(ctx, canvas.width, canvas.height, values);
	try { return canvas.toDataURL('image/png') || ''; } catch (e) { return ''; }
}

// Send the current picture to the engine. An empty overlay is the bare clear.
// The reply handlers set the flag that decides who draws; a refused or absent
// engine leaves the client-side drawing in charge.
function studioVideoOverlaySend() {
	if (!studioVideoOverlayCanSend()) { return false; }
	var width = studioVideoOverlayWidth;
	var height = studioVideoOverlayHeight;
	if (!(width > 0) || !(height > 0)) { return false; }
	var values = studioVideoOverlayValues();
	var signature = studioVideoOverlaySignature(width, height, values);
	if (signature === studioVideoOverlaySentSignature) { return false; }
	if (!studioVideoOverlayContent(values)) {
		if (!studioVideoEngineOverlay('', {
			ok: function () { studioVideoOverlayServerActive = false; },
			fail: function () { studioVideoOverlayServerActive = false; }
		})) { return false; }
		studioVideoOverlaySentSignature = signature;
		return true;
	}
	var png = studioVideoOverlayRasterize(width, height, values);
	if (!png) { return false; }
	if (!studioVideoEngineOverlay(png, {
		ok: function () { studioVideoOverlayServerActive = true; },
		fail: function () { studioVideoOverlayServerActive = false; }
	})) { return false; }
	studioVideoOverlaySentSignature = signature;
	return true;
}

function studioVideoOverlaySchedule() {
	if (!studioVideoOverlayCanSend() || typeof setTimeout !== 'function') { return false; }
	if (studioVideoOverlaySendTimer) {
		try { clearTimeout(studioVideoOverlaySendTimer); } catch (e) {}
	}
	studioVideoOverlaySendTimer = setTimeout(function () {
		studioVideoOverlaySendTimer = null;
		studioVideoOverlaySend();
	}, 150);
	return true;
}

// A new frame size is a new raster; a first frame after a restart must resend
// even when the controls have not moved.
function studioVideoOverlayNoteFrame(width, height) {
	if (!(width > 0) || !(height > 0)) { return; }
	if (width === studioVideoOverlayWidth && height === studioVideoOverlayHeight) { return; }
	studioVideoOverlayWidth = width;
	studioVideoOverlayHeight = height;
	studioVideoOverlaySchedule();
}

// The engine hook: record the frame size, then either leave the server's
// composite alone or paint the overlay client-side.
function studioVideoEngineDrawOverlay(ctx, width, height) {
	if (!ctx || !(width > 0) || !(height > 0)) { return; }
	studioVideoOverlayNoteFrame(width, height);
	if (studioVideoOverlayServerActive) { return; }
	studioVideoOverlayPaint(ctx, width, height, studioVideoOverlayValues());
}

// Stop/teardown hooks from 21_video_engine.js. Stop clears while the socket is
// still open; reset only forgets the preview's state.
function studioVideoEngineOverlayReset() {
	if (studioVideoOverlaySendTimer && typeof clearTimeout === 'function') {
		try { clearTimeout(studioVideoOverlaySendTimer); } catch (e) {}
	}
	studioVideoOverlaySendTimer = null;
	studioVideoOverlayServerActive = false;
	studioVideoOverlayWidth = 0;
	studioVideoOverlayHeight = 0;
	studioVideoOverlaySentSignature = '';
}

function studioVideoEngineOverlayStop() {
	if (studioVideoOverlayServerActive && typeof studioVideoEngineSend === 'function') {
		try { studioVideoEngineSend({ action: 'overlay' }); } catch (e) {}
	}
	studioVideoEngineOverlayReset();
}

// A gallery drawing is usable only when its value can be fetched by a browser:
// a PNG/data URL, an http(s) URL, or a root-relative URL that is not a bare
// filesystem path (a saved file such as /home/... is not served by the house).
function studioVideoOverlayLoadableImage(src) {
	src = String(src || '').trim();
	if (!src) { return false; }
	if (/^data:image\//i.test(src)) { return true; }
	if (/^https?:\/\/\S+$/i.test(src)) { return true; }
	if (/^\/\S*$/.test(src)) {
		return !/^\/(?:home|tmp|var|usr|opt|srv|mnt|root|proc|sys)\//i.test(src);
	}
	return false;
}

// GET /manager/marker/gallery answers { drawings: [ { paper, timestamp, image } ] }
// (see lib/JawnOS/Controller/manager_misc13.pm). Only rows whose image can be
// fetched are offered; the rest are named by the honest limitation below.
function studioVideoOverlayGalleryImages(response) {
	var drawings = (response && response.drawings) || [];
	var rows = [];
	for (var i = 0; i < drawings.length; i++) {
		var drawing = drawings[i] || {};
		var src = String(drawing.image || drawing.src || drawing.url || '');
		if (!studioVideoOverlayLoadableImage(src)) { continue; }
		rows.push({
			src: src,
			label: String(drawing.paper || drawing.timestamp || ('Drawing ' + (i + 1)))
		});
	}
	return rows;
}

function studioVideoOverlayMarkerStatus(text) {
	var status = studioVideoOverlayElement('studio_overlay_marker_status');
	if (status) { status.textContent = String(text || ''); }
}

function studioVideoOverlayMarkerLoad(src) {
	src = String(src || '').trim();
	studioVideoOverlayMarkerSource = src;
	studioVideoOverlayMarkerImage = null;
	studioVideoOverlaySchedule();
	if (!src) {
		studioVideoOverlayMarkerStatus(studioVideoOverlayT('No Marker drawing is chosen.'));
		return false;
	}
	if (!studioVideoOverlayLoadableImage(src)) {
		studioVideoOverlayMarkerStatus(studioVideoOverlayT('That is not an image URL or data URL. Use a Marker image export, then paste it here.'));
		return false;
	}
	try {
		var image = new Image();
		image.onload = function () {
			if (studioVideoOverlayMarkerSource !== src) { return; }
			studioVideoOverlayMarkerImage = image;
			studioVideoOverlayMarkerStatus(studioVideoOverlayT('Marker drawing loaded.'));
			studioVideoOverlaySchedule();
		};
		image.onerror = function () {
			if (studioVideoOverlayMarkerSource !== src) { return; }
			studioVideoOverlayMarkerImage = null;
			studioVideoOverlayMarkerStatus(studioVideoOverlayT('That Marker image could not be loaded.'));
		};
		image.src = src;
	}
	catch (e) {
		studioVideoOverlayMarkerImage = null;
		studioVideoOverlayMarkerStatus(studioVideoOverlayT('That Marker image could not be loaded.'));
		return false;
	}
	return true;
}

function studioVideoOverlayGalleryRender(response) {
	var select = studioVideoOverlayElement('studio_overlay_marker');
	var rows = studioVideoOverlayGalleryImages(response);
	if (select && typeof document !== 'undefined' && document.createElement) {
		while (select.firstChild) { select.removeChild(select.firstChild); }
		var blank = document.createElement('option');
		blank.value = '';
		blank.textContent = rows.length
			? studioVideoOverlayT('Choose a saved drawing')
			: studioVideoOverlayT('No saved drawings');
		select.appendChild(blank);
		for (var i = 0; i < rows.length; i++) {
			var option = document.createElement('option');
			option.value = rows[i].src;
			option.textContent = rows[i].label;
			select.appendChild(option);
		}
		select.disabled = !rows.length;
	}
	if (!rows.length) {
		studioVideoOverlayMarkerStatus(studioVideoOverlayT('The Marker gallery did not return a loadable image for these drawings. Open Marker, save the drawing as a picture, and paste its image URL below.'));
	}
	else {
		studioVideoOverlayMarkerStatus(studioVideoOverlayT('Choose a saved Marker drawing, or paste an image URL below.'));
	}
	return rows;
}

function studioVideoOverlayGalleryLoad() {
	studioVideoOverlayMarkerStatus(studioVideoOverlayT('Loading saved Marker drawings…'));
	if (typeof $ === 'undefined' || !$.ajax) {
		studioVideoOverlayGalleryRender(null);
		return false;
	}
	$.ajax({
		url: '/manager/marker/gallery',
		type: 'GET',
		dataType: 'json',
		success: function (response) { studioVideoOverlayGalleryRender(response); },
		error: function () {
			studioVideoOverlayGalleryRender(null);
			studioVideoOverlayMarkerStatus(studioVideoOverlayT('Saved Marker drawings could not be listed here. Open Marker, save the drawing as a picture, and paste its image URL below.'));
		}
	});
	return true;
}

function studioVideoOverlayRow(labelText) {
	var row = $('<div class="studio_video_overlay_row"></div>');
	row.css({ display: 'flex', alignItems: 'center', gap: '4px', flexWrap: 'wrap', minWidth: '0' });
	$('<span class="studio_video_overlay_label"></span>')
		.css({ opacity: '.75', minWidth: '40px' })
		.text(studioVideoOverlayT(labelText))
		.appendTo(row);
	return row;
}

function studioVideoOverlayField(labelText, control) {
	var field = $('<label class="studio_video_overlay_field"></label>');
	field.css({ display: 'inline-flex', alignItems: 'center', gap: '2px' });
	$('<span></span>').text(studioVideoOverlayT(labelText)).appendTo(field);
	field.append(control);
	return field;
}

function studioVideoOverlayInput(id, type, value, attrs) {
	var input = $('<input>').attr({ id: id, type: type });
	if (value !== undefined && value !== null) { input.val(value); }
	if (attrs) { input.attr(attrs); }
	return input;
}

function studioVideoOverlayBuild() {
	var rack = studioDom('#studio_video_overlay');
	if (!rack.length || rack.data('studioOverlayBuilt')) { return; }
	rack.data('studioOverlayBuilt', true);
	rack.attr('aria-hidden', 'false');
	rack.css({ display: 'flex', flexDirection: 'column', gap: '2px', fontSize: '11px' });

	var textRow = studioVideoOverlayRow('Text');
	textRow.append(studioVideoOverlayInput('studio_overlay_text', 'text', '', {
		placeholder: studioVideoOverlayT('Overlay text'),
		size: 10,
		style: 'flex:1 1 90px;min-width:64px;'
	}));
	textRow.append(studioVideoOverlayField('Size', studioVideoOverlayInput('studio_overlay_text_size', 'number', 36, {
		min: 4, max: 512, step: 1, style: 'width:48px'
	})));
	textRow.append(studioVideoOverlayField('Colour', studioVideoOverlayInput('studio_overlay_text_colour', 'color', '#ffffff', {
		style: 'width:30px;height:22px;padding:0'
	})));
	textRow.append(studioVideoOverlayField('X', studioVideoOverlayInput('studio_overlay_text_x', 'range', 8, {
		min: 0, max: 100, step: 1, style: 'width:56px'
	})));
	textRow.append(studioVideoOverlayField('Y', studioVideoOverlayInput('studio_overlay_text_y', 'range', 90, {
		min: 0, max: 100, step: 1, style: 'width:56px'
	})));
	textRow.append(studioVideoOverlayField('Opacity', studioVideoOverlayInput('studio_overlay_text_opacity', 'range', 1, {
		min: 0, max: 1, step: 0.05, style: 'width:56px'
	})));
	var fontSelect = $('<select>').attr('id', 'studio_overlay_text_font');
	for (var fi = 0; fi < studioVideoOverlayFonts.length; fi++) {
		$('<option>').attr('value', studioVideoOverlayFonts[fi]).text(studioVideoOverlayFonts[fi]).appendTo(fontSelect);
	}
	textRow.append(studioVideoOverlayField('Font', fontSelect));
	rack.append(textRow);

	var iconRow = studioVideoOverlayRow('Icon');
	var iconSelect = $('<select>').attr({ id: 'studio_overlay_icon', style: 'max-width:110px' });
	$('<option>').attr('value', '').text(studioVideoOverlayT('No icon')).appendTo(iconSelect);
	for (var ii = 0; ii < studioVideoOverlayIconChoices.length; ii++) {
		$('<option>')
			.attr('value', studioVideoOverlayIconChoices[ii].path)
			.text(studioVideoOverlayT(studioVideoOverlayIconChoices[ii].label))
			.appendTo(iconSelect);
	}
	iconRow.append(iconSelect);
	iconRow.append(studioVideoOverlayField('X', studioVideoOverlayInput('studio_overlay_icon_x', 'range', 88, {
		min: 0, max: 100, step: 1, style: 'width:56px'
	})));
	iconRow.append(studioVideoOverlayField('Y', studioVideoOverlayInput('studio_overlay_icon_y', 'range', 12, {
		min: 0, max: 100, step: 1, style: 'width:56px'
	})));
	iconRow.append(studioVideoOverlayField('Size', studioVideoOverlayInput('studio_overlay_icon_size', 'number', 64, {
		min: 8, max: 1024, step: 1, style: 'width:56px'
	})));
	iconRow.append(studioVideoOverlayField('Opacity', studioVideoOverlayInput('studio_overlay_icon_opacity', 'range', 1, {
		min: 0, max: 1, step: 0.05, style: 'width:56px'
	})));
	rack.append(iconRow);

	var markerRow = studioVideoOverlayRow('Marker');
	markerRow.append($('<button type="button" class="hover"></button>')
		.attr('id', 'studio_overlay_marker_refresh')
		.text(studioVideoOverlayT('Refresh drawings')));
	var markerSelect = $('<select>').attr({ id: 'studio_overlay_marker', style: 'max-width:150px' });
	$('<option>').attr('value', '').text(studioVideoOverlayT('No saved drawings')).appendTo(markerSelect);
	markerRow.append(markerSelect);
	markerRow.append($('<a class="hover"></a>')
		.attr({ id: 'studio_overlay_marker_open', href: '/manager/marker', target: '_blank', rel: 'noopener' })
		.text(studioVideoOverlayT('Open Marker')));
	markerRow.append(studioVideoOverlayField('X', studioVideoOverlayInput('studio_overlay_marker_x', 'range', 50, {
		min: 0, max: 100, step: 1, style: 'width:56px'
	})));
	markerRow.append(studioVideoOverlayField('Y', studioVideoOverlayInput('studio_overlay_marker_y', 'range', 50, {
		min: 0, max: 100, step: 1, style: 'width:56px'
	})));
	markerRow.append(studioVideoOverlayField('Size', studioVideoOverlayInput('studio_overlay_marker_size', 'range', 40, {
		min: 1, max: 100, step: 1, style: 'width:56px'
	})));
	markerRow.append(studioVideoOverlayField('Opacity', studioVideoOverlayInput('studio_overlay_marker_opacity', 'range', 1, {
		min: 0, max: 1, step: 0.05, style: 'width:56px'
	})));
	rack.append(markerRow);

	var markerUrlRow = $('<div class="studio_video_overlay_row"></div>');
	markerUrlRow.css({ display: 'flex', alignItems: 'center', gap: '4px', flexWrap: 'wrap' });
	markerUrlRow.append(studioVideoOverlayInput('studio_overlay_marker_url', 'text', '', {
		placeholder: studioVideoOverlayT('Marker image URL or data URL'),
		style: 'flex:1 1 140px;min-width:100px'
	}));
	markerUrlRow.append($('<span></span>')
		.attr('id', 'studio_overlay_marker_status')
		.css({ opacity: '.8' })
		.text(''));
	rack.append(markerUrlRow);

	studioDom('#studio_overlay_marker').on('change', function () {
		studioVideoOverlayMarkerLoad($(this).val());
	});
	studioDom('#studio_overlay_marker_url').on('change', function () {
		studioVideoOverlayMarkerLoad($(this).val());
	});
	studioDom('#studio_overlay_marker_refresh').on('click', function (e) {
		e.preventDefault();
		studioVideoOverlayGalleryLoad();
	});
	// Any control change is a new picture for the engine; the debounce inside
	// studioVideoOverlaySchedule keeps a dragged slider from flooding the socket.
	rack.on('change', function () { studioVideoOverlaySchedule(); });
	rack.on('input', function () { studioVideoOverlaySchedule(); });

	studioVideoOverlayGalleryLoad();
}

$(function () { studioVideoOverlayBuild(); });

// Run public/js/chunks/backgroundprinter.js in a tiny fake DOM and report how
// many times the backdrop canvas was cleared/drawn on three calls: the first
// picture, the same picture again, and a different picture. The same-picture
// call must not clear or redraw: assigning canvas.width/height clears the
// backing store, so a resize before the same-picture early return blanked the
// wallpaper on every poll.
'use strict';
const fs = require('fs');
const vm = require('vm');

const src = fs.readFileSync(process.argv[2], 'utf8');
let clears = 0;
let draws = 0;
const sources = [];
let blankPixels = false;
const ctx = {
	save() {},
	restore() {},
	clearRect() { clears++; },
	drawImage() { draws++; },
	getImageData() { return { data: blankPixels ? [0, 0, 0, 0] : [10, 20, 30, 255] }; }
};
const canvas = { width: 0, height: 0, style: {}, getContext() { return ctx; } };
// A phone reports a pixel ratio above one; the picture path must size the
// backing store in device pixels while pinning the CSS box to the viewport.
const windowRef = { devicePixelRatio: 2 };
function jq(sel) {
	if (sel === windowRef) { return { height: () => 300 }; }
	return { show() {}, width: () => 400, height: () => 300, css() {} };
}
let watchdogFn = null;
let movedTop = false;
const bodyFake = {
	insertBefore(c, h) { movedTop = true; c.parentNode = bodyFake; },
	appendChild(c) { movedTop = true; c.parentNode = bodyFake; }
};
const everythingFake = { parentNode: bodyFake };
const document = {
	body: bodyFake,
	getElementById(id) { return id === 'everything' ? everythingFake : canvas; }
};
let storedToggle = null;
const localStorage = { getItem() { return '1'; }, setItem(k, v) { if (k === 'background_images') { storedToggle = v; } } };
function ImageFake() {
	this.naturalWidth = 400;
	this.naturalHeight = 300;
	const self = this;
	Object.defineProperty(this, 'src', { set(value) {
		self._src = value;
		sources.push(value);
		if (self.onload) { self.onload(); }
	} });
}
const sandbox = {
	window: windowRef, document, $: jq, localStorage, Image: ImageFake,
	headerPrinter() {}, clotheslineHanger() {},
	setInterval(fn, ms) { watchdogFn = fn; return 7; }, clearInterval() {},
	console, Math, Date, isFinite, Number, String, Object, Array
};
vm.createContext(sandbox);
vm.runInContext(src, sandbox);

const picture = { kind: 'landscape', url: '/x.jpg', opacity: 1, tone: 'dark' };
sandbox.backgroundPrinter({ __specs: { wallpaper: picture } }, {});
const c1 = clears, d1 = draws;
sandbox.backgroundPrinter({ __specs: { wallpaper: picture } }, {});
const c2 = clears, d2 = draws;
sandbox.backgroundPrinter({ __specs: { wallpaper: { kind: 'landscape', url: '/y.jpg', opacity: 1 } } }, {});
// A press is held against an appointment poll already in flight with the old
// picture; the painter must use the held pick, not the late answer.
windowRef.displayWallpaperHold = {
	value: 'landscape:held',
	pick: { kind: 'landscape', url: '/held.jpg', opacity: 1, value: 'landscape:held' },
	until: Date.now() + 60000
};
const held_payload = { __specs: { wallpaper: { kind: 'landscape', url: '/old.jpg', opacity: 1, value: 'landscape:old' } } };
sandbox.backgroundPrinter(held_payload, {});
const held_src = sources.length ? sources[sources.length - 1] : null;
const d_held = draws;
// The backing store is lost (cleared away) but the pick is unchanged: the
// same-picture guard must not leave the canvas blank.
canvas.width = 0; canvas.height = 0;
sandbox.backgroundPrinter(held_payload, {});
const cleared_redraws = draws - d_held;
const d_cleared = draws;
// The forced repaint the circle-to-look search calls redraws it too.
const refreshed = sandbox.backgroundPrinterRefresh();
const refresh_redraws = draws - d_cleared;
const tone_before_poll = sandbox.jawnosWallpaperTone;
const window_tone_before_poll = windowRef.jawnosWallpaperTone;
// A poll lands during the circle-to-look wait with no wallpaper in it (the
// fallback path), then the search's forced repaint runs: it must repaint
// the last picture, not the wallpaper-less payload, and restore the toggle
// so the next poll does not hide the canvas again.
sandbox.backgroundPrinter({ __specs: {} }, {});
const d_after_poll = draws;
const refreshed_after_poll = sandbox.backgroundPrinterRefresh();
const refresh_after_poll_redraws = draws - d_after_poll;
const last_src = sources.length ? sources[sources.length - 1] : null;
// The backing store is lost again after the repaint (a later poll cleared
// it): the watchdog must bring the picture back on its own.
canvas.width = 0; canvas.height = 0;
const d_before_watchdog = draws;
if (watchdogFn) { watchdogFn(); }
const watchdog_redraws = draws - d_before_watchdog;
// Blank pixels at full size (the host WebView cleared the backing store):
// no DOM signal fires, so the watchdog must sample and repaint.
blankPixels = true;
const d_before_pixel_watchdog = draws;
if (watchdogFn) { watchdogFn(); }
const pixel_watchdog_redraws = draws - d_before_pixel_watchdog;
blankPixels = false;
// A hidden page skips the watchdog readback; showing it lets the check run again.
canvas.width = 0; canvas.height = 0;
document.hidden = true;
const d_hidden = draws;
if (watchdogFn) { watchdogFn(); }
const hidden_watchdog_redraws = draws - d_hidden;
document.hidden = false;
const d_shown = draws;
if (watchdogFn) { watchdogFn(); }
const shown_watchdog_redraws = draws - d_shown;
console.log(JSON.stringify({
	c1, d1, c2, d2, c3: clears, d3: draws, held_src,
	held_value: held_payload.__specs.wallpaper.value,
	backing: { width: canvas.width, height: canvas.height },
	css_height: canvas.style.height,
	cleared_redraws, refreshed, refresh_redraws,
	refreshed_after_poll, refresh_after_poll_redraws, last_src,
	moved_top: movedTop, watchdog_redraws, pixel_watchdog_redraws,
	hidden_watchdog_redraws, shown_watchdog_redraws,
	toggle_after_refresh: storedToggle,
	tone: tone_before_poll,
	window_tone: window_tone_before_poll
}));

#!/usr/bin/env node
// Exercise the landscape slideshow and the canvas-flush guard from
// public/js/screensaver.js with a fake canvas and a fake fetch.
//
// Only the named functions are evaluated: the file around them binds browser
// handlers at load time. Output is one assertion per line ("ok <name>" or
// "not ok <name>") and the exit status is the number of failures.

'use strict';

const fs = require('fs');
const vm = require('vm');

const source = fs.readFileSync(process.argv[2], 'utf8');
const manifestPath = process.argv[3];
const photoManifestPath = process.argv[4];

function extract(re) {
	const m = source.match(re);
	return m ? m[0] : null;
}

const readySrc = extract(/function ready\(img\) \{[\s\S]*?\n\t\}/);
const slideshowSrc = extract(/function slideshowRenderer\(canvas, layer\) \{[\s\S]*?\n\t\}/);
const flushSrc = extract(/function flushCanvas\(canvas, renderer\) \{[\s\S]*?\n\t\}/);
const dueSrc = extract(/function flushDue\(now, lastFlush, sceneChanged\) \{[\s\S]*?\n\t\}/);

let failures = 0;
function check(condition, name) {
	console.log((condition ? 'ok ' : 'not ok ') + name);
	if (!condition) { failures++; }
}

if (!readySrc || !slideshowSrc || !flushSrc || !dueSrc) {
	console.log('not ok the slideshow and flush functions are found');
	process.exit(1);
}

const manifest = JSON.parse(fs.readFileSync(manifestPath, 'utf8'));
const photoManifest = photoManifestPath ? JSON.parse(fs.readFileSync(photoManifestPath, 'utf8')) : { images: [] };

// --- fake canvas ------------------------------------------------------------
function FakeCtx() {
	this.calls = [];
	this.drawImages = [];
	this.globalAlpha = 1;
	this.globalCompositeOperation = 'source-over';
	this.fillStyle = '';
}
FakeCtx.prototype.fillRect = function () { this.calls.push('fillRect'); };
FakeCtx.prototype.drawImage = function (img, x, y, w, h) {
	this.drawImages.push({ src: img && img.src, alpha: this.globalAlpha, w: w, h: h });
};

function FakeCanvas(w, h) {
	this._w = w === undefined ? 800 : w;
	this._h = h === undefined ? 600 : h;
	this.widthSets = 0;
	this.heightSets = 0;
	this.getContextCalls = 0;
	this._ctx = null;
}
Object.defineProperty(FakeCanvas.prototype, 'width', {
	get: function () { return this._w; },
	set: function (v) { this._w = v; this.widthSets++; },
});
Object.defineProperty(FakeCanvas.prototype, 'height', {
	get: function () { return this._h; },
	set: function (v) { this._h = v; this.heightSets++; },
});
FakeCanvas.prototype.getContext = function () {
	this.getContextCalls++;
	if (!this._ctx) { this._ctx = new FakeCtx(); }
	return this._ctx;
};

// --- fake images and a synchronous fetch ------------------------------------
let imagesMade = 0;
function FakeImage() {
	imagesMade++;
	this.complete = false;
	this.naturalWidth = 1600;
	this.naturalHeight = 1000;
	this.width = 1600;
	this.height = 1000;
}
Object.defineProperty(FakeImage.prototype, 'src', {
	get: function () { return this._src; },
	set: function (v) { this._src = v; this.complete = true; },
});

function thenable(value) {
	return {
		then: function (fn) {
			const r = fn(value);
			return (r && typeof r.then === 'function') ? r : thenable(undefined);
		},
		catch: function () { return this; },
	};
}
function fakeFetch(url) {
	const list = (url && url.indexOf('/images/wallpapers/photos/') >= 0) ? photoManifest : manifest;
	const res = { json: function () { return thenable(list); } };
	return thenable(res);
}

const sandbox = {
	Math: Math,
	Array: Array,
	encodeURI: encodeURI,
	Image: FakeImage,
	fetch: fakeFetch,
	window: { innerWidth: 800, innerHeight: 600 },
	SLIDESHOW_SOURCES: [
		{ dir: '/images/screensavers/landscapes/', manifest: '/images/screensavers/landscapes/manifest.json' },
		{ dir: '/images/wallpapers/photos/', manifest: '/images/wallpapers/photos/manifest.json' }
	],
	SLIDESHOW_SECONDS: 90,
	SLIDESHOW_FADE: 1,
	FLUSH_MS: 90000,
};
vm.createContext(sandbox);
vm.runInContext(readySrc, sandbox);
vm.runInContext(slideshowSrc, sandbox);
vm.runInContext(flushSrc, sandbox);
vm.runInContext(dueSrc, sandbox);

// --- the manifest is the list the renderer loads ----------------------------
check(Array.isArray(manifest.images) && manifest.images.length >= 12 && manifest.images.length <= 16,
	'the manifest lists twelve to sixteen photos');
check(typeof manifest.seconds === 'number' && manifest.seconds >= 60 && manifest.seconds <= 120,
	'the manifest holds a slide length between a minute and two');
check(Array.isArray(photoManifest.images) && photoManifest.images.length === 54,
	'the photo groups add fifty-four staged photographs');

// --- the slideshow cycle ----------------------------------------------------
const canvas = new FakeCanvas();
const renderer = sandbox.slideshowRenderer(canvas, { getAttribute: function () { return null; } });
const ctx = canvas.getContext('2d');

check(canvas.width === 800 && canvas.height === 600, 'the renderer sizes the canvas to the window');
check(canvas.getContextCalls >= 1, 'the renderer takes a 2d context');

// first slide
ctx.drawImages.length = 0;
let changed = renderer.draw(1000, 0);
check(changed === false, 'the slideshow never asks for a scene-change flush');
check(ctx.drawImages.length === 1, 'the first slide draws one photo');
check(ctx.drawImages[0] && ctx.drawImages[0].alpha === 1, 'the first photo is fully opaque');
check(ctx.drawImages[0] && ctx.drawImages[0].src.indexOf('/images/screensavers/landscapes/') === 0,
	'the first slide comes from the landscape manifest');
check(imagesMade >= 2, 'the first and next photos are decoded up front');
check(renderer.nextDelay(0) === 90000, 'the first slide waits the whole interval');

// next slide begins: previous plus incoming at alpha 0
ctx.drawImages.length = 0;
renderer.draw(2000, 90);
check(ctx.drawImages.length === 2, 'a slide change crossfades from the previous photo');
check(ctx.drawImages[0] && ctx.drawImages[0].alpha === 1, 'the outgoing photo stays solid underneath');
check(ctx.drawImages[1] && ctx.drawImages[1].alpha === 0, 'the incoming photo starts transparent');
check(renderer.nextDelay(90) === 33, 'a fade asks for the next frame');

// mid-fade
ctx.drawImages.length = 0;
renderer.draw(2500, 90.5);
check(ctx.drawImages.length === 2, 'mid-fade draws both photos');
check(ctx.drawImages[1] && Math.abs(ctx.drawImages[1].alpha - 0.5) < 1e-9,
	'mid-fade draws the incoming photo at half alpha');

// fade done: one draw, then a long wait
ctx.drawImages.length = 0;
renderer.draw(3000, 91);
check(ctx.drawImages.length === 1, 'after the fade one photo is drawn');
check(renderer.nextDelay(91) === 89000, 'then the loop waits for the next slide again');
check(imagesMade >= 3, 'the photo after next is decoded before its turn');

// the cycle continues into the staged photo groups
ctx.drawImages.length = 0;
renderer.draw(5000, 90 * manifest.images.length);
check(ctx.drawImages.length >= 1 && ctx.drawImages[ctx.drawImages.length - 1].src.indexOf('/images/wallpapers/photos/') === 0,
	'the cycle continues into the photo groups');

// the cycle wraps (step through so every photo has been decoded once)
for (let i = 2; i < manifest.images.length + photoManifest.images.length; i++) { renderer.draw(3500 + i, i * 90); }
ctx.drawImages.length = 0;
renderer.draw(4000, 90 * (manifest.images.length + photoManifest.images.length));
check(ctx.drawImages.length === 2, 'the last slide crossfades back to the first');

// --- the flush guard --------------------------------------------------------
const flush = sandbox.flushCanvas;
const due = sandbox.flushDue;

const flushCanvasObj = new FakeCanvas();
const flushRenderer = sandbox.slideshowRenderer(flushCanvasObj, { getAttribute: function () { return null; } });
const beforeSets = flushCanvasObj.widthSets + flushCanvasObj.heightSets;
const beforeContexts = flushCanvasObj.getContextCalls;
const resized = flush(flushCanvasObj, flushRenderer);
check(resized === true, 'a sized canvas is flushed');
check(flushCanvasObj.width === 800 && flushCanvasObj.height === 600, 'the flush keeps the canvas size');
check(flushCanvasObj.widthSets + flushCanvasObj.heightSets > beforeSets,
	'the flush reassigns width and height to drop the backing store');
check(flushCanvasObj.getContextCalls > beforeContexts,
	'the flush reacquires the 2d context through resize');

const empty = new FakeCanvas(0, 0);
let touched = 0;
const guarded = flush(empty, { resize: function () { touched++; }, reset: function () { touched++; } });
check(guarded === false, 'a zero-size canvas is not flushed');
check(touched === 0, 'the guard stops before touching the renderer');

check(due(1000, 0, false) === false, 'the cadence does not flush early');
check(due(90000, 0, false) === true, 'the cadence flushes at the interval');
check(due(1000, 0, true) === true, 'a cartoon scene change flushes at once');

process.exit(failures);

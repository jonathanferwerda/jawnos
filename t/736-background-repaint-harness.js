// Run public/js/manager/backgroundprinter.js in a tiny fake DOM and report how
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
const ctx = {
	save() {},
	restore() {},
	clearRect() { clears++; },
	drawImage() { draws++; }
};
const canvas = { width: 0, height: 0, getContext() { return ctx; } };
const windowRef = {};
function jq(sel) {
	if (sel === windowRef) { return { height: () => 300 }; }
	return { show() {}, width: () => 400, height: () => 300, css() {} };
}
const document = { getElementById() { return canvas; } };
const localStorage = { getItem() { return '1'; }, setItem() {} };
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
	console, Math, Date, isFinite, Number, String, Object, Array
};
vm.createContext(sandbox);
vm.runInContext(src, sandbox);

const picture = { kind: 'landscape', url: '/x.jpg', opacity: 1 };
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
sandbox.backgroundPrinter({ __specs: { wallpaper: { kind: 'landscape', url: '/old.jpg', opacity: 1, value: 'landscape:old' } } }, {});
const held_src = sources.length ? sources[sources.length - 1] : null;
console.log(JSON.stringify({ c1, d1, c2, d2, c3: clears, d3: draws, held_src }));

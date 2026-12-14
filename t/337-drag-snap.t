# tests-for: public/js/manager/windows/02_fit.js public/js/manager/windows.js public/js/manager/windows/03_stack.js public/css/manager.css templates/layouts/manager.html.ep
# covers:    a drag to either edge draws the half the window will take, from one
#            shared geometry, and a window dragged out of a half (or a maximize)
#            is re-anchored so it stays under the pointer instead of trailing it.
#            A snap's stretch is a transform, so the box the view is read from is
#            the window's style position, not the transformed rect. The band that
#            owns a drop is a short reach in from the edge, not a share of the
#            desk, and the highlight and the drop ask the same helper.

use strict;
use warnings;

use FindBin;
use lib "$FindBin::Bin/lib", "t/lib";
use Test::More;
use File::Slurp qw(read_file);
use File::Temp qw(tempfile);
use RepoSource;

my $root = repo_root();
my $fit     = read_file("$root/public/js/manager/windows/02_fit.js");
my $layout  = read_file("$root/templates/layouts/manager.html.ep");
my $windows = read_file("$root/public/js/manager/windows.js");
my $stack   = read_file("$root/public/js/manager/windows/03_stack.js");
my $css     = read_file("$root/public/css/manager.css");

# --- one geometry for the snap and its highlight ----------------------------
like($fit, qr/function windowHalfRect\(side\)/, 'the half box is one helper');
like($fit, qr/var box = windowHalfRect\(to\);/, 'windowHalfski applies that box');
like($fit, qr/function windowHalfEdgeAt\(x\)/, 'the band that owns a drop is one helper');
like($fit, qr/var to = side \|\| windowHalfEdgeAt\(mouse\.x\)/, 'the drop asks the band');
like($fit, qr/var edge = windowHalfEdgeAt\(d\.x\) !== ''/, 'the drag stop asks the band');
like($windows, qr/windowHalfEdgeAt\(at\.x\)/, 'the highlight asks that same band');
like($fit, qr/var JAWNOS_HALF_EDGE = 32;/, 'the band is a short reach in from the edge');
unlike($fit, qr{ww \) / 10}, 'not a share of the desk (fit)');
unlike($windows, qr{ww \) / 10}, 'not a share of the desk (preview)');
like($windows, qr/var half = windowHalfRect\(edge\);/, 'the drag preview draws that same box');
like($windows, qr/box\.attr\('snap', 'half'\)/, 'marked so the highlight can read differently');
like($css, qr/#window_tile_preview\[snap="half"\] \{/, 'the half highlight is its own style');
like($css, qr/#window_tile_preview\[snap="half"\] \{[^}]*border-style: solid;/s, 'a solid edge rather than the slot hint');
like($fit, qr/function windowHalfSide\(win, left, width\)/, 'a half is read from its view or its saved box');
like($fit, qr/var half = windowHalfSide\(win, winLeft, winWidth\);/, 'windowFit asks which half it stands in');
like($fit, qr/if \(half_box\) \{ top_limit = half_box\.top; \}/,
	'a half keeps its title bar under the taskbar only');

# --- an edge no longer hides the preview ------------------------------------
unlike($windows, qr/if \(at\.x < \(ww \/ 10\) \|\| at\.x > \(ww - \(ww \/ 10\)\)\) \{ box\.hide\(\); return; \}/,
	'the edge branch no longer hides the outline');

# --- a pile let go above the line snaps every card, not just the held one ---
# The windows below the held one are lifted with it and land with it; one snap
# for the hand's card left the rest of the pile jumping into place.
like($fit, qr/windowTiledBlockEls\(win, dragGroup\)/,
	'the snap takes the whole block the drag carried');
like($fit, qr/\$\.each\(block, function\(i, el\) \{ jawnosWindowEffect\(\$\(el\), 'snap'\); \}\);/,
	'every card in that block receives the snap');
unlike($fit, qr/if \(Math\.abs\(was - ok\) > 0\.5 && typeof jawnosWindowEffect == 'function'\) \{\s*jawnosWindowEffect\(pd, 'snap'\);\s*\}/s,
	'the held window is no longer the only one animated');

# --- the restored window is re-anchored on the pointer ----------------------
like($fit, qr/var home_left = parseFloat\(win\.css\('left'\)\) \|\| 0;/, 'the old left is read before the resize');
like($fit, qr/var inst = win\.data\('ui-draggable'\);/, 'the live draggable is in reach');
like($fit, qr/var live = win\.data\('ui-draggable'\);/, 'the bind trusts the live widget, not the class');
like($fit, qr/win\.draggable\('destroy'\)/, 'a leftover class is rebuilt, not trusted');
like($fit, qr/inst\.offset\.click\.left \+= home_left - left;/, 'its grab anchor moves to the restored width');
like($fit, qr/'left': left \}\);/, 'the window is put under the pointer at once');
like($fit, qr/Math\.max\(0, Math\.min\(view_w - wide, left\)\)/, 'and the first frame is kept on the desk');

# --- the geometry itself, played in a bare context --------------------------
my $node = `command -v node 2>/dev/null`;
chomp $node if defined $node;
SKIP: {
	skip 'node is needed to play the half box', 1 unless $node && -x $node;

	my ($fh, $harness) = tempfile(SUFFIX => '.js', UNLINK => 1);
	print $fh <<'JS';
'use strict';
const fs = require('fs');
const vm = require('vm');

let bottom = 0;
let dock_search = false;
const windowStub = { width: 1920, height: 1080, visualViewport: null };
const documentStub = {};

function chain() {
	return {
		length: 0,
		on: function () { return this; },
		closest: function () { return { length: 0 }; },
		offset: function () { return { top: 0 }; },
		width: function () { return 0; },
		height: function () { return 0; }
	};
}
function $(sel) {
	if (sel === windowStub) {
		return {
			on: function () { return this; },
			width: function () { return windowStub.width; },
			height: function () { return windowStub.height; }
		};
	}
	if (sel === documentStub) { return chain(); }
	if (sel === '#search_entanglement') {
		return { closest: function () { return { length: dock_search ? 1 : 0 }; } };
	}
	if (sel === '#pseudonym_home') {
		return { length: dock_search ? 1 : 0, offset: function () { return { top: 900 }; } };
	}
	return chain();
}

const sandbox = {
	window: windowStub,
	document: documentStub,
	navigator: { userAgent: 'test' },
	$: $,
	setTimeout: setTimeout,
	clearTimeout: clearTimeout,
	console: console,
	headerHeight: 40,
	windowBottomClearance: function () { return bottom; }
};
vm.createContext(sandbox);
vm.runInContext(fs.readFileSync(process.argv[2], 'utf8'), sandbox);

let failures = 0;
function eq(name, got, want) {
	if (got !== want) { failures++; console.log('not ok - ' + name + ': ' + got + ' != ' + want); }
	else { console.log('ok - ' + name); }
}

let r = sandbox.windowHalfRect('left');
eq('the left half starts at the edge', r.left, 0);
eq('the half is half the desk wide', r.width, 960);
eq('it starts under the header', r.top, 40);
eq('it reaches the foot', r.height, 1040);
eq('and knows its side', r.side, 'left');

r = sandbox.windowHalfRect('right');
eq('the right half starts at the middle', r.left, 960);
eq('the right half is half the desk wide', r.width, 960);
eq('and knows its side', r.side, 'right');

// the band that turns a drop into the half: a short reach, so moving a window
// toward a side to sit nearer it is not read as asking for half the screen
eq('the band is a short reach in from the edge', sandbox.JAWNOS_HALF_EDGE, 32);
eq('the left edge is the left band', sandbox.windowHalfEdgeAt(8), 'left');
eq('a hand near the left edge is still the band', sandbox.windowHalfEdgeAt(30), 'left');
eq('a hand just inside the band is not', sandbox.windowHalfEdgeAt(33), '');
eq('a tenth of the desk in is not the band', sandbox.windowHalfEdgeAt(192), '');
eq('the middle is not the band', sandbox.windowHalfEdgeAt(960), '');
eq('a tenth in from the right is not the band', sandbox.windowHalfEdgeAt(1728), '');
eq('the right edge is the right band', sandbox.windowHalfEdgeAt(1912), 'right');
eq('a hand 33 in from the right is not', sandbox.windowHalfEdgeAt(1887), '');
eq('a phone or a missing point is no band', sandbox.windowHalfEdgeAt(null), '');

bottom = 50;
r = sandbox.windowHalfRect('left');
eq('a bottom bar shortens the half', r.height, 990);

// with the search riding a bottom dock, the foot stops at the dock's top
bottom = 0;
dock_search = true;
sandbox.jawnosDockTop = function () { return false; };
sandbox.jawnosSideDock = function () { return false; };
sandbox.jawnosDockHidden = function () { return false; };
r = sandbox.windowHalfRect('right');
eq('the dock top is the foot when the search rides it', r.height, 860);

process.exit(failures ? 1 : 0);
JS
	close $fh;

	my $out = `$node "$harness" "$root/public/js/manager/windows/02_fit.js" 2>&1`;
	my $rc = $? >> 8;
	diag($out) if $rc;
	is($rc, 0, 'windowHalfRect draws the box the window will take');
}

# --- a half is fitted to its own side, not the full desk --------------------
# A snapped window moves the rail to the other half, so the clothesline is not
# over it. A restored half is fitted before windowDimensionSetter writes its
# view, so windowFit reads the side from the saved box as well.
SKIP: {
	skip 'node is needed to play the half fit', 1 unless $node && -x $node;

	my ($hfh, $half_fit_harness) = tempfile(SUFFIX => '.js', UNLINK => 1);
	print $hfh <<'JS';
'use strict';
const fs = require('fs');
const vm = require('vm');
const windowStub = { width: 1600, height: 1000, visualViewport: null };

function El(attrs, style) {
	this.length = 1;
	this.attrs = attrs || {};
	this.style = style || {};
}
El.prototype.attr = function (k, v) {
	if (v === undefined) { return this.attrs[k]; }
	this.attrs[k] = v;
	return this;
};
El.prototype.removeAttr = function (k) { delete this.attrs[k]; return this; };
El.prototype.css = function (k, v) {
	if (v === undefined) { return (this.style[k] === undefined) ? '' : String(this.style[k]); }
	this.style[k] = v;
	return this;
};
El.prototype.width = function (v) {
	if (v === undefined) { return parseFloat(this.style.width) || 0; }
	this.style.width = v + 'px';
	return this;
};
El.prototype.height = function (v) {
	if (v === undefined) { return parseFloat(this.style.height) || 0; }
	this.style.height = v + 'px';
	return this;
};
El.prototype.hasClass = function () { return false; };
El.prototype.find = function () { return { each: function () {} }; };

function chain() {
	return { length: 0, on: function () { return this; }, closest: function () { return { length: 0 }; } };
}
function $(sel) {
	if (sel === windowStub) {
		return { on: function () { return this; }, width: function () { return windowStub.width; }, height: function () { return windowStub.height; } };
	}
	if (sel instanceof El) { return sel; }
	return chain();
}

const sandbox = {
	window: windowStub,
	document: {},
	navigator: { userAgent: 'test' },
	$: $,
	Math: Math,
	Number: Number,
	isFinite: isFinite,
	parseFloat: parseFloat,
	numeral: function (v) { return { format: function () { return String(parseFloat(v)); }, value: function () { return parseFloat(v); } }; },
	getComputedStyle: function () { return { overflow: 'visible' }; },
	headerHeight: 44,
	windowTopLimit: function () { return 81; },
	windowBottomClearance: function () { return 47; },
	windowPhoneChecker: function () { return false; },
	windowTiledSlot: function () { return -1; },
	reservedSpots: { header: 40 },
	clothesLinePos: { exists: 1 },
	clothesLineHeight: 40
};
vm.createContext(sandbox);
vm.runInContext(fs.readFileSync(process.argv[2], 'utf8'), sandbox);

let failures = 0;
function eq(name, got, want) {
	if (got === want) { console.log('ok - ' + name); }
	else { failures++; console.log('not ok - ' + name + ': ' + got + ' != ' + want); }
}

// a right half: 800 wide at 800, under the taskbar at 44, to the foot at 953
let w = new El({ view: 'right' }, { left: '800px', top: '44px', width: '800px', height: '909px' });
sandbox.windowFit(w);
eq('a right half keeps its title bar under the taskbar, not the clothesline', parseFloat(w.style.top), 44);
eq('and keeps the half foot', parseFloat(w.style.height), 909);

// a restored window is fitted before windowDimensionSetter writes the view:
// the saved box itself is the half
w = new El({}, { left: '800px', top: '44px', width: '800px', height: '909px' });
sandbox.windowFit(w);
eq('a restored half is read from its box', parseFloat(w.style.top), 44);
eq('and its foot too', parseFloat(w.style.height), 909);

w = new El({ view: 'left' }, { left: '0px', top: '44px', width: '800px', height: '909px' });
sandbox.windowFit(w);
eq('a left half keeps the same top and foot', parseFloat(w.style.top), 44);
eq('and the same height', parseFloat(w.style.height), 909);

// a free window in the middle is still under the clothesline
w = new El({}, { left: '900px', top: '44px', width: '480px', height: '909px' });
sandbox.windowFit(w);
eq('a free window still clears the clothesline', parseFloat(w.style.top), 81);
eq('and gives the band to the foot', parseFloat(w.style.height), 872);

// a maximize is not a half: it still owns the full desk and its rail
w = new El({ view: 'max' }, { left: '0px', top: '44px', width: '1600px', height: '909px' });
sandbox.windowFit(w);
eq('a maximize still clears the clothesline', parseFloat(w.style.top), 81);
eq('and gives the band to its foot', parseFloat(w.style.height), 872);

process.exit(failures ? 1 : 0);
JS
	close $hfh;

	my $half_fit_out = `$node "$half_fit_harness" "$root/public/js/manager/windows/02_fit.js" 2>&1`;
	my $half_fit_rc = $? >> 8;
	diag($half_fit_out) if $half_fit_rc;
	is($half_fit_rc, 0, 'windowFit keeps a half clear of the clothesline');
}

# --- an effect's transform cannot change the view a window wears ------------
# The snap's stretch is a scale, and offset() is the transformed rect: its first
# frame read an 800-wide half as a shifted free window, so windowDimensionSetter
# wrote the half box over free_dimensions and the drag out of a half had nothing
# left to restore. The view is classified on the style box, which no transform
# touches.
like($stack, qr/var off = w\.offset\(\);/, 'the setter still reads the live offset');
like($stack, qr/if \(!off\) \{ return; \}/, 'a hidden window has no box to measure and keeps its view');
like($stack, qr/var top = parseFloat\(w\.css\('top'\)\);/, 'the top is the style position');
like($stack, qr/var left = parseFloat\(w\.css\('left'\)\);/, 'and the left is too');
like($stack, qr/if \(isNaN\(top\)\) \{ top = off\.top; \}/, 'a style position that is not a length falls back to offset');
like($stack, qr/if \(isNaN\(left\)\) \{ left = off\.left; \}/, 'both edges fall back');
like($stack, qr/jawnos_app_places\[app\] = \{ width: width, height: height/,
	'a pinned window teaches the press preview its place');
like($stack, qr/else \{ delete jawnos_app_places\[app\]; \}/,
	'an unpinned window drops its place from the preview');
like($fit, qr/delete jawnos_app_places\[app\]/, 'releasing the pin drops it too');

# --- the classification, played against a stretched box --------------------
SKIP: {
	skip 'node is needed to play the dimension setter', 1 unless $node && -x $node;

	my ($sfh, $setter_harness) = tempfile(SUFFIX => '.js', UNLINK => 1);
	print $sfh <<'JS';
'use strict';
const fs = require('fs');
const vm = require('vm');
const source = fs.readFileSync(process.argv[2], 'utf8');

// 1600 wide: a half is 800 at 0 or 800, its foot under an empty header.
const windowStub = { width: 1600, height: 1000 };

function El(attrs, style, offset) {
	this.length = 1;
	this.attrs = attrs || {};
	this.style = style || {};
	this.off = offset;
	this.pinned = !!(attrs && attrs.pinned);
}
El.prototype.attr = function (k, v) {
	if (v === undefined) { return this.attrs[k]; }
	this.attrs[k] = v;
	return this;
};
El.prototype.css = function (k) {
	return (this.style[k] === undefined) ? '' : String(this.style[k]);
};
El.prototype.width = function () { return parseFloat(this.style.width) || 0; };
El.prototype.height = function () { return parseFloat(this.style.height) || 0; };
El.prototype.offset = function () { return this.off; };

function chain() {
	return { on: function () { return this; }, width: function () { return 0; }, height: function () { return 0; } };
}
function $(sel) {
	if (sel === windowStub) {
		return { on: function () { return this; }, width: function () { return windowStub.width; }, height: function () { return windowStub.height; } };
	}
	return chain();
}

const sandbox = {
	window: windowStub,
	document: {},
	$: $,
	JSON: JSON,
	Math: Math,
	Date: Date,
	console: console,
	windowPhoneChecker: function () { return false; },
	windowPlaceIsLocked: function (w) { return !!w.pinned; },
	settingSetter: function () {},
	jawnos_app_places: {},
	reservedSpots: { header: 0 },
	clothesLinePos: { exists: 0 },
	clothesLineHeight: 0
};
vm.createContext(sandbox);
vm.runInContext(source, sandbox);

let failures = 0;
function eq(name, got, want) {
	if (got === want) { console.log('ok - ' + name); }
	else { failures++; console.log('not ok - ' + name + ': ' + got + ' != ' + want); }
}

// scale(.93,.96) around the middle: the half's 0/44 box measures as 28/60.
let w = new El({ view: 'left', free_dimensions: '{"width":480,"height":640}' },
	{ left: '0px', top: '44px', width: '800px', height: '798px' }, { left: 28, top: 60 });
sandbox.windowDimensionSetter(w);
eq('a stretched left half stays the left half', w.attrs.view, 'left');
eq('and its last free box is not overwritten', w.attrs.free_dimensions, '{"width":480,"height":640}');

w = new El({ view: 'right' },
	{ left: '800px', top: '44px', width: '800px', height: '798px' }, { left: 828, top: 60 });
sandbox.windowDimensionSetter(w);
eq('a stretched right half stays the right half', w.attrs.view, 'right');

// a free window is recorded from its style box, not the transformed rect
w = new El({ view: '' },
	{ left: '200px', top: '100px', width: '480px', height: '640px' }, { left: 228, top: 116 });
sandbox.windowDimensionSetter(w);
eq('a free window is measured by its style box', w.attrs.free_dimensions,
	'{"width":480,"height":640,"top":100,"left":200,"vw":1600,"vh":1000}');

// a hidden window has no offset at all: it keeps the view and the box it has
w = new El({ view: 'left', free_dimensions: '{"width":480,"height":640}' },
	{ left: '0px', top: '44px', width: '800px', height: '798px' }, undefined);
sandbox.windowDimensionSetter(w);
eq('a hidden window keeps its view', w.attrs.view, 'left');
eq('and its saved box', w.attrs.free_dimensions, '{"width":480,"height":640}');

// --- the press preview learns a pinned window's place -----------------------
sandbox.jawnos_app_places = { music: { left: 1, top: 1, width: 1, height: 1, vw: 1, vh: 1 } };
w = new El({ view: 'right', app: 'music', pinned: true },
	{ left: '800px', top: '44px', width: '800px', height: '798px' }, { left: 800, top: 44 });
sandbox.windowDimensionSetter(w);
eq('a pinned half teaches the press preview its place', sandbox.jawnos_app_places.music.left, 800);
eq('with the box it wears', sandbox.jawnos_app_places.music.width, 800);
eq('and the screen it was saved on', sandbox.jawnos_app_places.music.vw, 1600);

// a restore is still the place, even while the save is held off
sandbox.jawnos_app_places.studio = { left: 1, top: 1, width: 1, height: 1, vw: 1, vh: 1 };
w = new El({ view: 'right', app: 'studio', pinned: true, place_restoring: '1' },
	{ left: '800px', top: '44px', width: '800px', height: '798px' }, { left: 800, top: 44 });
sandbox.windowDimensionSetter(w);
eq('a restoring pin still teaches the preview', sandbox.jawnos_app_places.studio.left, 800);

// unpinning drops it: the next press must cascade
w = new El({ view: 'right', app: 'music' },
	{ left: '800px', top: '44px', width: '800px', height: '798px' }, { left: 800, top: 44 });
sandbox.windowDimensionSetter(w);
eq('an unpinned window drops its place from the preview', sandbox.jawnos_app_places.music, undefined);

process.exit(failures ? 1 : 0);
JS
	close $sfh;

	my $setter_out = `$node "$setter_harness" "$root/public/js/manager/windows/03_stack.js" 2>&1`;
	my $setter_rc = $? >> 8;
	diag($setter_out) if $setter_rc;
	is($setter_rc, 0, 'a transform does not change the half a window wears');
}

# --- a bar change re-fits the window that owns the foot ---------------------
# The dock's Transparent row and a bars pass both call one helper, which re-fits
# only a visible half or maximized window through the helper that placed it, and
# leaves a window whose foot is already right alone.
like($fit, qr/function windowMaxRect\(\)/, 'the maximized box is one helper');
like($fit, qr/var box = windowMaxRect\(\);/, 'the maximizer applies that box');
# A phone's normal window is already the full glass, so its maximize must be
# full width and the measured foot - the old 98%/80% box was narrower and only a
# little taller than the window it "maximized".
unlike($fit, qr/width: '98%'/, 'a phone maximize is not narrower than a normal window');
unlike($fit, qr/height: tall \? tall/, 'a phone maximize is not a fixed share of the desk');
like($fit, qr/return \{\s*left: '0px',\s*top: top,\s*width: '100%',\s*height: Math\.max\(200, desk\.height - top - windowBottomClearance\(\)\)/s,
	'the phone takes the same measured box as the desk');
# The maximize control is the one title-bar control that used to answer a click
# alone; on a phone a tap after a drag can arrive as a touchend with no click.
like($fit, qr/\$\(document\)\.on\('click touchend', '\.maximize_button'/, 'a phone tap reaches Maximize on touchend too');
like($fit, qr/e\.stopPropagation\(\);\s*e\.preventDefault\(\);\s*var timestamp = \$\(this\)\.closest\('\.wind'\)\.attr\('timestamp'\)/s,
	'and that tap is held back from firing a second time as a click');
# Restore gives back the box the maximize left, including where the window had
# been dragged, instead of a fixed 500px.
like($fit, qr/win\.attr\('free_dimensions', JSON\.stringify\(\{/, 'a phone maximize keeps the box it leaves');
like($fit, qr/win\.css\(\{ 'position':'fixed', 'height': pd\.height, 'width': pd\.width, 'top': pd\.top, 'left': pd\.left \}\);/,
	'and Restore puts that box back');
# A quick drag is a drag, not a title-bar click: the old duration-only test
# reset the dragged window's size (and read the page-load timestamp).
like($fit, qr/!moved && now - dragStartedAt < jawnosWindowFitTune\('--window_drag_click_ms', 250\)/,
	'only a press that did not move is the title-bar click');
like($fit, qr/var stamp = win\.attr\('timestamp'\);/, 'the click path reads the dragged window, not the page-load stamp');
like($fit, qr/function jawnosWindowFootApply\(\)/, 'a bar change has one re-fit');
like($fit, qr/if \(view != 'max' && view != 'left' && view != 'right'\) \{ return; \}/,
	'only a half or a maximize owns the foot');
like($fit, qr/if \(!win\.is\(':visible'\) \|\| win\.hasClass\('window_full_viewport'\) \|\| win\.hasClass\('window_music_full'\)\) \{ return; \}/,
	'a hidden, whole-glass or restored-full-screen window keeps its box');
like($fit, qr/windowMaximizer\(win\.attr\('timestamp'\), win\.attr\('app'\)\)/,
	'a maximized window takes its box again');
like($fit, qr/else \{ windowHalfski\(win, view\); \}/, 'a half takes its box again');

SKIP: {
	skip 'node is needed to play the foot re-fit', 1 unless $node && -x $node;

	my ($ffh, $foot_harness) = tempfile(SUFFIX => '.js', UNLINK => 1);
	print $ffh <<'JS';
'use strict';
const fs = require('fs');
const vm = require('vm');

function El(opts) {
	this.length = 1;
	this.attrs = { view: opts.view, timestamp: opts.timestamp || '7', app: opts.app || 'app' };
	this.visible = opts.visible !== false;
	this.full = !!opts.full;
	this[0] = { style: { height: opts.height } };
}
El.prototype.attr = function (k, v) {
	if (v === undefined) { return this.attrs[k]; }
	this.attrs[k] = v;
	return this;
};
El.prototype.is = function () { return this.visible; };
El.prototype.hasClass = function () { return this.full; };

const windows = [];
function $(sel) {
	if (sel === '.wind') {
		return {
			length: windows.length,
			each: function (fn) { windows.forEach(function (w, i) { fn.call(w, i, w); }); }
		};
	}
	if (sel instanceof El) { return sel; }
	return { length: 0, on: function () { return this; }, closest: function () { return this; } };
}

const calls = { max: [], half: [] };
const sandbox = {
	window: { width: 1600, height: 1000 },
	document: {},
	$: $,
	Math: Math,
	JSON: JSON,
	console: console,
	windowPhoneChecker: function () { return false; },
	reservedSpots: { header: 0 },
	clothesLinePos: { exists: 0 },
	clothesLineHeight: 0
};
vm.createContext(sandbox);
vm.runInContext(fs.readFileSync(process.argv[2], 'utf8'), sandbox);

// stand in for the two appliers, so a call is visible and the box it writes is
// the box the next pass must read
sandbox.windowMaxRect = function () { return { height: '1000px' }; };
sandbox.windowHalfRect = function (view) { return { height: view == 'left' ? 960 : 970 }; };
sandbox.windowMaximizer = function (ts, app) {
	calls.max.push(ts + '/' + app);
	windows.forEach(function (w) {
		if (w.attrs.timestamp == ts && w.attrs.app == app && w.attrs.view == 'max') { w[0].style.height = '1000px'; }
	});
};
sandbox.windowHalfski = function (w, view) {
	calls.half.push(view);
	w[0].style.height = (view == 'left') ? '960px' : '970px';
};

let failures = 0;
function eq(name, got, want) {
	if (got === want) { console.log('ok - ' + name); }
	else { failures++; console.log('not ok - ' + name + ': ' + got + ' != ' + want); }
}

windows.push(
	new El({ view: 'max', height: '940px' }),
	new El({ view: 'max', height: '1000px' }),
	new El({ view: 'left', height: '900px' }),
	new El({ view: 'right', height: '970px' }),
	new El({ view: '', height: '500px' }),
	new El({ view: 'left', height: '900px', visible: false }),
	new El({ view: 'left', height: '900px', full: true }),
	new El({ view: 'minimized', height: '900px' })
);

sandbox.jawnosWindowFootApply();
eq('the stale maximize takes its box again', calls.max.join(','), '7/app');
eq('and only the stale half does', calls.half.join(','), 'left');

calls.max = [];
calls.half = [];
sandbox.jawnosWindowFootApply();
eq('a second pass changes nothing', calls.max.length + calls.half.length, 0);

process.exit(failures ? 1 : 0);
JS
	close $ffh;

	my $foot_out = `$node "$foot_harness" "$root/public/js/manager/windows/02_fit.js" 2>&1`;
	my $foot_rc = $? >> 8;
	diag($foot_out) if $foot_rc;
	is($foot_rc, 0, 'a bar change re-fits the half and the maximize');
}

# --- the page zoom is the divisor of every desk measurement ------------------
# The page's UI zoom paints a CSS pixel larger than a screen pixel, while the
# viewport is still counted in screen pixels. A half, a fit or the backdrop's
# share taken straight from the viewport therefore lands past the edge the
# person can see: a window keeps its pixel height and its foot is cut off, and
# the left/right split falls beyond the visual middle. One reader on the layout
# answers the factor, and the half desk, the fit, the maximize and the backdrop
# share all divide by it.
like($layout, qr/function jawnosZoomFactor\(\)/, 'the layout has one reader for the page zoom');
like($layout, qr/jawnos_zoom_factor_memo = pct \/ 100;/, 'it answers a factor');
like($layout, qr/var raw = \(document\.documentElement\.style\.zoom \|\| ''\)/, 'read from the root the zoom is applied to');
like($fit, qr/function windowHalfDesk\(\)/, 'the half desk is one helper');
like($fit, qr/\$\(window\)\.width\(\) \/ zoom/, 'and it divides the viewport by the factor');
like($fit, qr/var viewW = view\.width \/ zoom;/, 'the window fit does too');
like($stack, qr/var half_share = Math\.round\(5000 \/ zoom\) \/ 100;/, 'the backdrop half is a zoom-correct share');
unlike($stack, qr/\$\(window\)\.width\(\) \/ 2/, 'not a pixel half of the viewport');

# A page zoom moves no viewport pixel, so the fit it asks for is forced past the
# "viewport did not really change" short-circuit; without that, every window
# would keep its pixel height and lose its foot at a scale above 100%.
like($fit, qr/function windowFitAllSoon\(force\)/, 'the re-fit takes a force flag');
like($fit, qr/if \(same && !force\) \{ return; \}/, 'a forced fit skips the unchanged-viewport return');
like($fit, qr/var keyboard = !force && windowPhoneChecker\(\)/, 'and a forced fit is not read as the on-screen keyboard');
like($layout, qr/if \(pct > 200\) \{ pct = 200; \}/, 'the applied scale is held to the slider top');

SKIP: {
	skip 'node is needed to play a zoomed half', 1 unless $node && -x $node;

	my ($zfh, $zoom_harness) = tempfile(SUFFIX => '.js', UNLINK => 1);
	print $zfh <<'JS';
'use strict';
const fs = require('fs');
const vm = require('vm');
const windowStub = { width: 1920, height: 1080, visualViewport: null };

function chain() {
	return {
		length: 0,
		on: function () { return this; },
		closest: function () { return { length: 0 }; },
		offset: function () { return { top: 0 }; },
		width: function () { return 0; },
		height: function () { return 0; },
		css: function () { return this; }
	};
}
function $(sel) {
	if (sel === windowStub) {
		return {
			on: function () { return this; },
			width: function () { return windowStub.width; },
			height: function () { return windowStub.height; }
		};
	}
	return chain();
}

const sandbox = {
	window: windowStub,
	document: {},
	navigator: { userAgent: 'test' },
	$: $,
	Math: Math,
	console: console,
	headerHeight: 40,
	windowBottomClearance: function () { return 0; },
	windowPhoneChecker: function () { return false; },
	jawnosZoomFactor: function () { return 2; }
};
vm.createContext(sandbox);
vm.runInContext(fs.readFileSync(process.argv[2], 'utf8'), sandbox);

let failures = 0;
function eq(name, got, want) {
	if (got === want) { console.log('ok - ' + name); }
	else { failures++; console.log('not ok - ' + name + ': ' + got + ' != ' + want); }
}

// At 200% the visible desk is half the viewport: 1920 screen pixels are 960
// CSS pixels, so a half is 480 wide and the visible middle sits at 480.
let r = sandbox.windowHalfRect('left');
eq('a zoomed left half is half of the visible desk', r.width, 480);
eq('and starts at the edge', r.left, 0);
r = sandbox.windowHalfRect('right');
eq('a zoomed right half starts at the visible middle', r.left, 480);
eq('and is the same width', r.width, 480);

// The snap writes a percentage of the viewport, so the share that lands on the
// visible middle at 200% is a quarter, not a half.
let style = {};
let win = {
	length: 1,
	0: { getBoundingClientRect: function () { return null; } },
	attr: function () { return ''; },
	css: function (k, v) {
		if (k && typeof k === 'object') {
			for (var n in k) { style[n] = k[n]; }
			return this;
		}
		if (v === undefined) { return (style[k] === undefined) ? '' : String(style[k]); }
		style[k] = v;
		return this;
	}
};
sandbox.windowDimensionSetter = function () {};
sandbox.windowHalfski(win, 'right');
eq('the snapped half is half the visible width', style.width, '50%');
eq('and its left is the visible middle', style.left, '25%');

process.exit(failures ? 1 : 0);
JS
	close $zfh;

	my $zoom_out = `$node "$zoom_harness" "$root/public/js/manager/windows/02_fit.js" 2>&1`;
	my $zoom_rc = $? >> 8;
	diag($zoom_out) if $zoom_rc;
	is($zoom_rc, 0, 'a half is read and written against the zoomed desk');
}

# --- a phone maximize is a real maximize, and Restore gives the old box -----
# The phone's ordinary window is already full width, so the old 98%/80% box was
# narrower and only a little taller. The phone now takes the measured desk box,
# and the box it leaves is saved so Restore (and a drag out) can return to it.
SKIP: {
	skip 'node is needed to play the phone maximize', 1 unless $node && -x $node;

	my ($pfh, $phone_max_harness) = tempfile(SUFFIX => '.js', UNLINK => 1);
	print $pfh <<'JS';
'use strict';
const fs = require('fs');
const vm = require('vm');

const state = { restoreVisible: false };

function El(attrs, style) {
	this.length = 1;
	this.attrs = attrs || {};
	this.style = style || {};
	this.shown = true;
}
El.prototype.attr = function (k, v) {
	if (v === undefined) { return this.attrs[k]; }
	this.attrs[k] = v;
	return this;
};
El.prototype.removeAttr = function (k) { delete this.attrs[k]; return this; };
El.prototype.css = function (k, v) {
	if (k && typeof k === 'object') {
		for (const n in k) { this.style[n] = k[n]; }
		return this;
	}
	if (v === undefined) { return (this.style[k] === undefined) ? '' : String(this.style[k]); }
	this.style[k] = v;
	return this;
};
El.prototype.show = function () { this.shown = true; if (this.isRestore) { state.restoreVisible = true; } return this; };
El.prototype.hide = function () { this.shown = false; if (this.isRestore) { state.restoreVisible = false; } return this; };
El.prototype.is = function () { return this.shown; };
El.prototype.find = function () {
	return { is: function () { return state.restoreVisible; } };
};

const win = new El(
	{ timestamp: '111', app: 'clock', view: '' },
	{ position: 'fixed', width: '100%', height: '71.28%', top: '184px', left: '0px' }
);
const restore = new El({}, {});
restore.isRestore = true;
const maximize = new El({}, {});
const contents = new El({}, {});

const bySel = {
	'#window_111': win,
	'#window_111_restore': restore,
	'#window_111_maximize': maximize,
	'#window_contents_111': contents
};

function chain() {
	return { length: 0, on: function () { return this; }, closest: function () { return { length: 0 }; } };
}
const windowStub = { width: 390, height: 844, visualViewport: null };
function $(sel) {
	if (sel === windowStub) {
		return { on: function () { return this; }, width: function () { return 390; }, height: function () { return 844; } };
	}
	if (sel === documentStub) { return chain(); }
	if (typeof sel === 'string' && bySel[sel]) { return bySel[sel]; }
	if (sel instanceof El) { return sel; }
	return chain();
}
const documentStub = {};

const sandbox = {
	window: windowStub,
	document: documentStub,
	navigator: { userAgent: 'Android' },
	screen: { width: 390, height: 844 },
	Math: Math,
	JSON: JSON,
	parseFloat: parseFloat,
	setTimeout: setTimeout,
	clearTimeout: clearTimeout,
	console: console,
	$: $,
	jawnosZoomFactor: function () { return 1; },
	windowTopLimit: function () { return 40; },
	windowBottomClearance: function () { return 0; },
	windowDimensionSetter: function () {},
	jawnosWindowEffect: function () {}
};
vm.createContext(sandbox);
vm.runInContext(fs.readFileSync(process.argv[2], 'utf8'), sandbox);

let failures = 0;
function eq(name, got, want) {
	if (got === want) { console.log('ok - ' + name); }
	else { failures++; console.log('not ok - ' + name + ': ' + got + ' != ' + want); }
}

eq('the phone maximize is full width', sandbox.windowMaxRect().width, '100%');
eq('and reaches the measured foot', sandbox.windowMaxRect().height, '804px');

sandbox.windowMaximizer('111');
eq('maximize keeps the box it left', JSON.parse(win.attrs.free_dimensions).height, '71.28%');
eq('and puts the full width on', win.style.width, '100%');
eq('and the measured height', win.style.height, '804px');
eq('and the top', win.style.top, 40);
eq('the restore control is showing', state.restoreVisible, true);

sandbox.windowRestore('111');
eq('restore gives the old width back', win.style.width, '100%');
eq('and the old height', win.style.height, '71.28%');
eq('and the old top', win.style.top, '184px');
eq('the saved box is spent', win.attrs.free_dimensions, undefined);
eq('the maximize control is showing again', state.restoreVisible, false);

win.style.height = '620px';
delete win.attrs.free_dimensions;
sandbox.windowRestore('111');
eq('a phone window with no saved box comes back at the ordinary height', win.style.height, '71.28%');

process.exit(failures ? 1 : 0);
JS
	close $pfh;

	my $phone_max_out = `$node "$phone_max_harness" "$root/public/js/manager/windows/02_fit.js" 2>&1`;
	my $phone_max_rc = $? >> 8;
	diag($phone_max_out) if $phone_max_rc;
	is($phone_max_rc, 0, 'a phone maximize fills the desk and Restore gives the old box back');
}

done_testing();

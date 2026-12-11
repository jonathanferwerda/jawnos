# tests-for: public/js/manager/studio/24_video_overlay.js
# covers:    The Video panel's client-side text/icon/Marker overlay: the rack it
#            builds into #studio_video_overlay, the draw hook the engine calls,
#            the values it reads on every frame, the Marker gallery route and
#            the honest limitation when a saved drawing is not loadable.

use strict;
use warnings;
use utf8;
no warnings 'once';

use FindBin;
use lib "$FindBin::Bin/lib", "t/lib";
use Test::More;
use JawnOSTest;
use File::Temp qw(tempfile);
use JSON::PP qw(decode_json);

sub slurp {
	my ($path) = @_;
	open my $fh, '<', $path or die "cannot read $path: $!";
	local $/;
	my $text = <$fh>;
	close $fh;
	return $text;
}

my $root = $FindBin::Bin;
$root =~ s{/t$}{};

my $overlay = slurp("$root/public/js/manager/studio/24_video_overlay.js");
my $index   = slurp("$root/public/js/manager/studio.js");
my $markup  = slurp("$root/templates/studio/markup.html.ep");

# --- the index and the empty container ---------------------------------------
like($index, qr/24_video_overlay\.js/, 'the studio index names the overlay part');
like($markup, qr/id="studio_video_overlay"[^>]*>\s*<\/div>/,
	'the overlay container starts empty in the markup');

# --- the rack is built into the container ------------------------------------
like($overlay, qr/studioDom\('#studio_video_overlay'\)/, 'the rack targets #studio_video_overlay');
like($overlay, qr/rack\.length[^\n]*return/, 'the rack does nothing when the container is absent');
like($overlay, qr/rack\.append\(/, 'the controls are appended into the container');
like($overlay, qr/studioVideoOverlayBuild\(\)/, 'a build function assembles the rack');

foreach my $id (qw(
	studio_overlay_text studio_overlay_text_size studio_overlay_text_colour
	studio_overlay_text_x studio_overlay_text_y studio_overlay_text_opacity
	studio_overlay_text_font
	studio_overlay_icon studio_overlay_icon_x studio_overlay_icon_y
	studio_overlay_icon_size studio_overlay_icon_opacity
	studio_overlay_marker studio_overlay_marker_url studio_overlay_marker_x
	studio_overlay_marker_y studio_overlay_marker_size studio_overlay_marker_opacity
	studio_overlay_marker_status studio_overlay_marker_refresh
	studio_overlay_marker_open
)) {
	like($overlay, qr/\Q$id\E/, "the rack builds #$id");
}

like($overlay, qr/studioVideoOverlayIconChoices/, 'the icon picker has a small built-in set');
like($overlay, qr{/images/make believe/camera\.png}, 'the icon picker reuses an existing Studio icon');
like($overlay, qr/studioVideoOverlayFonts/, 'the text font is a fixed list');
like($overlay, qr/'sans-serif'/, 'the fallback font is a safe sans-serif');

# --- the draw hook ------------------------------------------------------------
like($overlay, qr/function studioVideoEngineDrawOverlay\s*\(\s*ctx\s*,\s*width\s*,\s*height\s*\)/,
	'the engine hook is defined with the engine signature');
like($overlay, qr/studioVideoOverlayValues\(\)/, 'the hook reads the control values on each call');
like($overlay, qr/document\.getElementById/, 'the values come from the controls in the document');
like($overlay, qr/textSize[\s\S]*textColour[\s\S]*textFont[\s\S]*textX[\s\S]*textY[\s\S]*textOpacity/,
	'the text size, colour, font, position and opacity are read');
like($overlay, qr/iconSize[\s\S]*iconX[\s\S]*iconY[\s\S]*iconOpacity/,
	'the icon size, position and opacity are read');
like($overlay, qr/markerX[\s\S]*markerY[\s\S]*markerSize[\s\S]*markerOpacity/,
	'the Marker size, position and opacity are read');

like($overlay, qr/ctx\.globalAlpha\s*=\s*values\.textOpacity/, 'text is drawn with its alpha');
like($overlay, qr/ctx\.strokeText\(values\.text/, 'the text is stroked for contrast');
like($overlay, qr/ctx\.fillText\(values\.text/, 'the text is filled');
like($overlay, qr/studioVideoOverlayContrast\(/, 'the outline colour contrasts with the text');
like($overlay, qr/ctx\.globalAlpha\s*=\s*values\.iconOpacity/, 'the icon is drawn with its alpha');
like($overlay, qr/ctx\.globalAlpha\s*=\s*values\.markerOpacity/, 'the Marker image is drawn with its alpha');
like($overlay, qr/ctx\.drawImage\(icon/, 'the icon is drawn with drawImage');
like($overlay, qr/ctx\.drawImage\(marker/, 'the Marker image is drawn with drawImage');

like($overlay, qr/ctx\.save\(\)/, 'the hook saves the canvas state');
like($overlay, qr/ctx\.restore\(\)/, 'the hook restores the canvas state');
like($overlay, qr/finally\s*\{\s*ctx\.restore\(\)/, 'the restore runs even when a draw throws');
like($overlay, qr/catch \(e\) \{\}/, 'a missing image or draw error is swallowed');

# --- identity when nothing is chosen -----------------------------------------
like($overlay, qr/if \(values\.text[^)]*\)/, 'text is drawn only when text is present');
like($overlay, qr/if \(values\.icon\)/, 'the icon is drawn only when one is chosen');
like($overlay, qr/studioVideoOverlayDrawable\(studioVideoOverlayMarkerImage\)/,
	'the Marker image is drawn only when it has loaded');
like($overlay, qr/function studioVideoOverlayDrawable\s*\(/, 'a loaded-image guard exists');

# --- Marker: the gallery route, the picker and the honest limit --------------
like($overlay, qr{url:\s*'/manager/marker/gallery'}, 'the Marker picker calls the gallery route');
like($overlay, qr/type:\s*'GET'/, 'the gallery is a GET');
like($overlay, qr/studioVideoOverlayGalleryImages/, 'the gallery response is read for drawings');
like($overlay, qr/drawing\.image/, 'the drawing image field is the one read');
like($overlay, qr/data:image/, 'a PNG data URL is accepted as an image');
like($overlay, qr/href:\s*'\/manager\/marker'/, 'the Open Marker link points at /manager/marker');
like($overlay, qr/studioVideoOverlayInput\('studio_overlay_marker_url'/, 'a URL field is offered for a Marker export');
like($overlay, qr/did not return a loadable image for these drawings/,
	'the control says when the gallery is not directly loadable');
like($overlay, qr/paste its image URL below/, 'the control names the next step');
like($overlay, qr/studioVideoOverlayMarkerImage\s*=\s*null/, 'an unusable source clears the image instead of faking one');

# --- the overlay is client-side only -----------------------------------------
like($overlay, qr/client-side/, 'the part says the overlay is client-side');
like($overlay, qr/server-side composite/, 'the part names the server-side composite as a follow-up');

# --- behaviour in node --------------------------------------------------------
my $node = `command -v node 2>/dev/null`;
chomp $node if defined $node;
SKIP: {
	skip 'node is not available', 38 unless $node && -x $node;

	my $HARNESS = <<'JS';
var fs = require('fs'), vm = require('vm');
var code = fs.readFileSync(process.argv[2], 'utf8');
var elements = {}, calls = [], imageAutoLoad = true;

function makeElement(value) {
	var el = {
		value: (value === undefined ? '' : String(value)),
		textContent: '',
		disabled: false,
		firstChild: null,
		children: [],
		appendChild: function (child) {
			this.children.push(child);
			if (!this.firstChild) { this.firstChild = child; }
			return child;
		},
		removeChild: function (child) {
			var at = this.children.indexOf(child);
			if (at >= 0) { this.children.splice(at, 1); }
			this.firstChild = this.children.length ? this.children[0] : null;
			return child;
		},
		setAttribute: function () {},
		removeAttribute: function () {}
	};
	return el;
}

function makeCtx() {
	return {
		saved: 0, restored: 0, globalAlpha: 1,
		save: function () { this.saved++; },
		restore: function () { this.restored++; },
		fillText: function (text, x, y) {
			calls.push({ kind: 'fillText', text: String(text), x: x, y: y, alpha: this.globalAlpha });
		},
		strokeText: function (text, x, y) {
			calls.push({ kind: 'strokeText', text: String(text), x: x, y: y, alpha: this.globalAlpha });
		},
		drawImage: function (image, x, y, w, h) {
			calls.push({ kind: 'drawImage', x: x, y: y, w: w, h: h, alpha: this.globalAlpha });
		}
	};
}

function FakeImage() {
	var self = this;
	self.complete = true;
	self.naturalWidth = 32;
	self.naturalHeight = 32;
	self.width = 32;
	self.height = 32;
	Object.defineProperty(self, 'src', {
		get: function () { return self._src; },
		set: function (v) {
			self._src = v;
			if (imageAutoLoad && typeof self.onload === 'function') { self.onload(); }
		}
	});
}

var sandbox = {
	document: {
		getElementById: function (id) { return elements[id] || null; },
		createElement: function () { return makeElement(''); },
		addEventListener: function () {}
	},
	Image: FakeImage,
	console: console,
	jawnosT: function (text) { return text; },
	$: function (arg) {
		if (typeof arg === 'function') { return; }
		return { length: 0 };
	}
};
sandbox.window = sandbox;
vm.createContext(sandbox);
vm.runInContext(code, sandbox, { filename: '24_video_overlay.js' });

function reset() {
	elements = {};
	calls = [];
	sandbox.studioVideoOverlayIconCache = {};
	sandbox.studioVideoOverlayMarkerImage = null;
	sandbox.studioVideoOverlayMarkerSource = '';
	imageAutoLoad = true;
	sandbox.Image = FakeImage;
}

var result = {};

reset();
var ctx = makeCtx();
sandbox.studioVideoEngineDrawOverlay(ctx, 640, 360);
result.identity = { saved: ctx.saved, restored: ctx.restored, calls: calls.length };

reset();
elements['studio_overlay_text'] = makeElement('Hello');
elements['studio_overlay_text_size'] = makeElement('40');
elements['studio_overlay_text_colour'] = makeElement('#ff0000');
elements['studio_overlay_text_x'] = makeElement('25');
elements['studio_overlay_text_y'] = makeElement('75');
elements['studio_overlay_text_opacity'] = makeElement('0.5');
elements['studio_overlay_text_font'] = makeElement('Verdana, sans-serif');
ctx = makeCtx();
sandbox.studioVideoEngineDrawOverlay(ctx, 400, 200);
var fill = null, stroke = null;
calls.forEach(function (c) {
	if (c.kind === 'fillText') { fill = c; }
	if (c.kind === 'strokeText') { stroke = c; }
});
result.text = { saved: ctx.saved, restored: ctx.restored, fill: fill, stroke: stroke, font: ctx.font, strokeStyle: ctx.strokeStyle };

reset();
elements['studio_overlay_icon'] = makeElement('/images/make believe/camera.png');
elements['studio_overlay_icon_x'] = makeElement('50');
elements['studio_overlay_icon_y'] = makeElement('50');
elements['studio_overlay_icon_size'] = makeElement('64');
elements['studio_overlay_icon_opacity'] = makeElement('0.75');
ctx = makeCtx();
sandbox.studioVideoEngineDrawOverlay(ctx, 320, 240);
var draws = calls.filter(function (c) { return c.kind === 'drawImage'; });
result.icon = { draws: draws.length, draw: draws[0] || null };

reset();
elements['studio_overlay_icon'] = makeElement('/images/missing.png');
sandbox.Image = function () { throw new Error('no image'); };
ctx = makeCtx();
var threw = false;
try { sandbox.studioVideoEngineDrawOverlay(ctx, 320, 240); } catch (e) { threw = true; }
result.missing = {
	threw: threw,
	restored: ctx.restored,
	draws: calls.filter(function (c) { return c.kind === 'drawImage'; }).length
};

reset();
var loaded = sandbox.studioVideoOverlayMarkerLoad('data:image/png;base64,AAAA');
elements['studio_overlay_marker_x'] = makeElement('50');
elements['studio_overlay_marker_y'] = makeElement('50');
elements['studio_overlay_marker_size'] = makeElement('40');
elements['studio_overlay_marker_opacity'] = makeElement('0.6');
ctx = makeCtx();
sandbox.studioVideoEngineDrawOverlay(ctx, 320, 240);
draws = calls.filter(function (c) { return c.kind === 'drawImage'; });
result.marker = {
	loaded: loaded ? true : false,
	hasImage: !!sandbox.studioVideoOverlayMarkerImage,
	draws: draws.length,
	draw: draws[0] || null
};

reset();
var bad = sandbox.studioVideoOverlayMarkerLoad('/home/jawn/photo.png');
result.badMarker = {
	returned: bad ? true : false,
	hasImage: !!sandbox.studioVideoOverlayMarkerImage,
	images: sandbox.studioVideoOverlayGalleryImages({ drawings: [{ image: '/home/jawn/photo.png' }] }).length
};

reset();
var seen = null;
var select = makeElement('');
var status = makeElement('');
elements['studio_overlay_marker'] = select;
elements['studio_overlay_marker_status'] = status;
sandbox.$ = function () { return { length: 0 }; };
sandbox.$.ajax = function (opts) {
	seen = opts;
	opts.success({ drawings: [{ paper: 'drawing one', image: 'data:image/png;base64,AAAA' }] });
};
var started = sandbox.studioVideoOverlayGalleryLoad();
result.gallery = {
	started: started ? true : false,
	url: seen && seen.url,
	method: seen && seen.type,
	options: select.children.map(function (o) { return { value: o.value, text: o.textContent }; }),
	disabled: !!select.disabled,
	status: status.textContent
};

reset();
seen = null;
select = makeElement('');
status = makeElement('');
elements['studio_overlay_marker'] = select;
elements['studio_overlay_marker_status'] = status;
sandbox.$ = function () { return { length: 0 }; };
sandbox.$.ajax = function (opts) {
	seen = opts;
	opts.success({ drawings: [{ paper: 'photo', image: '/home/jawn/photo.png' }] });
};
sandbox.studioVideoOverlayGalleryLoad();
result.galleryDead = {
	url: seen && seen.url,
	options: select.children.map(function (o) { return { value: o.value, text: o.textContent }; }),
	disabled: !!select.disabled,
	status: status.textContent,
	hasImage: !!sandbox.studioVideoOverlayMarkerImage,
	images: sandbox.studioVideoOverlayGalleryImages({ drawings: [{ image: '/home/jawn/photo.png' }] }).length
};

process.stdout.write(JSON.stringify(result));
JS

	my ($hh, $harness) = tempfile(SUFFIX => '.js', UNLINK => 1);
	print $hh $HARNESS;
	close $hh;
	my $raw = `$node "$harness" "$root/public/js/manager/studio/24_video_overlay.js" 2>&1`;
	my $got = eval { decode_json($raw) };
	ok($got, 'the overlay script runs under node') or diag($raw);

	if ($got) {
	is($got->{identity}{saved}, 1, 'the empty overlay still saves state once');
	is($got->{identity}{restored}, 1, 'the empty overlay restores state once');
	is($got->{identity}{calls}, 0, 'the empty overlay draws nothing (identity)');

	is($got->{text}{fill}{text}, 'Hello', 'the text value is drawn');
	cmp_ok(abs($got->{text}{fill}{x} - 100), '<', 0.001, 'text x is a percentage of the width');
	cmp_ok(abs($got->{text}{fill}{y} - 150), '<', 0.001, 'text y is a percentage of the height');
	cmp_ok(abs($got->{text}{fill}{alpha} - 0.5), '<', 0.001, 'the text alpha comes from the opacity control');
	is($got->{text}{stroke}{text}, 'Hello', 'the text is stroked as well as filled');
	like($got->{text}{font}, qr/^40px Verdana, sans-serif$/, 'the text uses the chosen size and safe font');
	like($got->{text}{strokeStyle}, qr/^#(?:000000|ffffff)$/, 'the outline contrasts with the text colour');
	is($got->{text}{restored}, 1, 'the text draw restores state');

	is($got->{icon}{draws}, 1, 'a chosen icon is drawn once');
	cmp_ok(abs($got->{icon}{draw}{alpha} - 0.75), '<', 0.001, 'the icon alpha comes from the opacity control');
	is($got->{icon}{draw}{w}, 64, 'the icon is fitted to its chosen size (width)');
	is($got->{icon}{draw}{h}, 64, 'the icon is fitted to its chosen size (height)');

	ok(!$got->{missing}{threw}, 'a missing image never makes the draw throw');
	is($got->{missing}{restored}, 1, 'a missing image still restores state');
	is($got->{missing}{draws}, 0, 'a missing image draws nothing');

	ok($got->{marker}{loaded}, 'a Marker PNG data URL is accepted');
	ok($got->{marker}{hasImage}, 'the Marker image is loaded');
	is($got->{marker}{draws}, 1, 'the loaded Marker image is drawn');
	cmp_ok(abs($got->{marker}{draw}{alpha} - 0.6), '<', 0.001, 'the Marker alpha comes from the opacity control');
	cmp_ok(abs($got->{marker}{draw}{w} - 128), '<', 0.001, 'the Marker size is a percentage of the width');

	ok(!$got->{badMarker}{returned}, 'a filesystem path is refused as a Marker image');
	ok(!$got->{badMarker}{hasImage}, 'a refused Marker source leaves no image');
	is($got->{badMarker}{images}, 0, 'the gallery reader drops a filesystem path');

	ok($got->{gallery}{started}, 'the gallery load starts');
	is($got->{gallery}{url}, '/manager/marker/gallery', 'the gallery route is called');
	is($got->{gallery}{method}, 'GET', 'the gallery request is a GET');
	is(scalar @{ $got->{gallery}{options} }, 2, 'a usable drawing becomes an option');
	is($got->{gallery}{options}[1]{value}, 'data:image/png;base64,AAAA', 'the option carries the PNG data URL');
	ok(!$got->{gallery}{disabled}, 'the picker is enabled when a drawing is usable');

	is(scalar @{ $got->{galleryDead}{options} }, 1, 'an unusable gallery offers no fake image');
	ok($got->{galleryDead}{disabled}, 'the picker is disabled when nothing is loadable');
	like($got->{galleryDead}{status}, qr/did not return a loadable image/,
		'the control states the honest limitation');
	ok(!$got->{galleryDead}{hasImage}, 'the unusable gallery loads no image');
	is($got->{galleryDead}{images}, 0, 'the unusable gallery yields no image rows');
	}
}

done_testing();

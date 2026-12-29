# tests-for: public/js/manager/persona_canvas.js public/js/manager/persona_face.js templates/persona/character.html.ep templates/layouts/manager.html.ep templates/persona/overlay.html.ep templates/persona/face_demo.html.ep lib/JawnOS/Domain/GuideCharacters.pm public/images/characters/froggoli/base.png desktop/jawnos_desktop/face_cairo.py desktop/tests/test_face_cairo.py desktop/tests/fixtures/froggoli.svg
# covers:    the Canvas2D backend for the persona face: the renderer compiles
#            the mounted SVG rig into a Path2D model and paints it on a sibling
#            canvas with the SVG hidden, without double-attaching on remount;
#            the SVG path is still the fallback when the renderer or a DOM
#            parent is absent (node sandbox and pose renders); the manager
#            bundle and the demo/overlay pages load persona_canvas.js before
#            persona_face.js and keep persona_face.js next to the companion;
#            a headless-Chromium smoke paints one character at rest and checks
#            the canvas exists, is non-blank, hides the svg and has painted;
#            and the GTK cairo counterpart in desktop/jawnos_desktop/face_cairo.py
#            parses and passes its Python tests when python3 + cairo exist.

use strict;
use warnings;

use FindBin;
use lib "$FindBin::Bin/lib", "t/lib";
use Test::More;
use File::Slurp qw(read_file);
use File::Temp qw(tempdir tempfile);
use JSON::PP ();
use MIME::Base64 qw(encode_base64);
use Mojo::Template;
use RepoSource qw(repo_root);

my $root = repo_root();
my $canvas_js = "$root/public/js/manager/persona_canvas.js";
my $face_js   = "$root/public/js/manager/persona_face.js";
my $face_ep   = "$root/templates/persona/face.html.ep";
my $demo_ep   = "$root/templates/persona/face_demo.html.ep";
my $overlay_ep = "$root/templates/persona/overlay.html.ep";
my $core_pm   = "$root/lib/JawnOS/Manager/Core1_tables_hooks.pm";
my $guide_md  = "$root/docs/guide-characters.md";
my $cairo_py  = "$root/desktop/jawnos_desktop/face_cairo.py";
my $cairo_t   = "$root/desktop/tests/test_face_cairo.py";
my $cairo_svg = "$root/desktop/tests/fixtures/froggoli.svg";

ok(-f $_, "the file exists: $_")
	for $canvas_js, $face_js, $face_ep, $demo_ep, $overlay_ep, $core_pm, $guide_md,
		$cairo_py, $cairo_t, $cairo_svg;

my $canvas = read_file($canvas_js);
my $face   = read_file($face_js);
my $core   = read_file($core_pm);
my $guide  = read_file($guide_md);
my $cairo  = read_file($cairo_py);
my $cairo_test = read_file($cairo_t);
my $cairo_fixture = read_file($cairo_svg);

# --- the Canvas2D renderer source -------------------------------------------
like($canvas, qr/^function thejawnCanvasAvailable\(\)/m, 'the canvas renderer exposes the availability probe');
like($canvas, qr/^function thejawnCanvasBuild\(svg\)/m, 'the canvas renderer compiles a rig model');
like($canvas, qr/^function thejawnCanvasPaint\(ctx, model, params, opts\)/m, 'and paints a frame onto a 2D context');
like($canvas, qr/^function thejawnCanvasInvalidate\(model\)/m, 'and can invalidate/rebuild a model');
like($canvas, qr/^function thejawnCanvasSyncWeather\(model, kind\)/m, 'weather markup is compiled lazily and resynced');
like($canvas, qr/^function thejawnCanvasCompositeGroup\(ctx, node, model, state, opacity, matrix\)/m,
	'partially transparent groups composite on a scratch canvas');
like($canvas, qr/thejawnCanvasCompositeGroup\(ctx, node, model, state, opacity, matrix\)/,
	'and the arms group takes that compositing path at 0 < arms < 1');
like($canvas, qr/if \(typeof Path2D !== 'function'\) \{ return null; \}/,
	'a host without Path2D cannot build a model and keeps the SVG path');

# --- the face wiring source -------------------------------------------------
like($face, qr/^function thejawnFaceCanvasMirror\(svg\)/m, 'the face mirrors svg transform/opacity onto the canvas');
like($face, qr/^function thejawnFaceCanvasPaintFrame\(svg, params, opts\)/m, 'the face paints canvas frames');
like($face, qr/Measure every paint: a host without ResizeObserver/,
	'the paint frame re-measures on a host without ResizeObserver (jawn-web)');
like($face, qr/^function thejawnFaceCanvasMeasure\(svg\)/m, 'the face measures the canvas host');
like($face, qr/^function thejawnFaceCanvasRebuild\(svg\)/m, 'the face rebuilds the compiled model after markup changes');
like($face, qr/^function thejawnFaceCanvasAttach\(svg\)/m, 'the face attaches a sibling canvas once');
like($face, qr/^function thejawnFaceSetSpeaking\(svg, on, opts\)/m, 'the face exposes a per-rig speaking switch');
like($face, qr/^function thejawnFaceAnnounceSpeaking\(on, seconds, text\)/m, 'and a page-level speech broadcast');
like($face, qr/addEventListener\('jawnos:speaking'/, 'the face listens for the speaking event');
like($face, qr/^function thejawnFaceSpeakMouth\(t\)/m, 'the speaking mouth is a pure syllable clock');
like($canvas, qr/data-mouth-sx/, 'the canvas reads the raster mouth scale');
like($canvas, qr/node\.armRaster = true;/, 'the canvas keeps painted arm layers visible at rest');
like($face, qr/data-arm-mode/, 'the apply step detects painted arm layers');

my $build_refs = () = $face =~ /thejawnCanvasBuild\(svg\)/g;
cmp_ok($build_refs, '>=', 2, 'the model is built at attach and rebuilt on remount/install');
like($face, qr/if \(svg\.__thejawnCanvas\) \{ thejawnFaceCanvasRebuild\(svg\); \}\n\s*else \{ thejawnFaceCanvasAttach\(svg\); \}/,
	'mount reuses an existing box by rebuilding, otherwise attaches once');
like($face, qr/if \(svg\.__thejawnCanvas\) \{ return svg\.__thejawnCanvas; \}/,
	'attach returns the existing canvas box on a second call');
like($face, qr/if \(!svg\.parentNode \|\| !svg\.ownerDocument/,
	'attach refuses a rig with no DOM parent/ownerDocument');
like($face, qr/if \(!model\) \{ return null; \}/,
	'a failed model build leaves the DOM untouched');
like($face, qr/if \(svg\.style\) \{ svg\.style\.visibility = 'hidden'; \}/,
	'attach hides the source SVG');
like($face, qr/wrap\.className = 'thejawn-face-canvas-host';/, 'attach wraps the SVG in the canvas host');
like($face, qr/canvas\.className = 'thejawn-face-canvas';/, 'attach creates the sibling canvas');
like($face, qr/new ResizeObserver\(/, 'attach tracks host size with ResizeObserver');
like($face, qr/new MutationObserver\(/, 'attach mirrors svg style mutations');
like($face, qr/new IntersectionObserver\(/, 'attach watches visibility with IntersectionObserver');
like($face, qr/svg\.__thejawnFaceOffscreen = !!\(e && !e\.isIntersecting\);/,
	'and marks an offscreen host hidden');
like($face, qr/svg\.__thejawnFaceOffscreen === true/, 'the animation loop treats an offscreen rig as hidden');
like($face, qr/ratioCap: 2/, 'the canvas backing ratio is capped at 2');
like($face, qr/thejawnCanvasPaint\(ctx, box\.model, box\.params, box\.opts\);/,
	'the frame painter calls the compiled canvas renderer');
like($face, qr/if \(svg\.__thejawnCanvas && svg\.__thejawnCanvas\.model\) \{ draw\(0\); \}/,
	'a reduced-motion face repaints on wake, so weather changes reach its canvas');
like($face, qr/svg\.__thejawnCanvas\.model/,
	'the apply step enters the canvas branch only when a model exists');

# canvas branch still updates host-facing SVG state (attributes / CSS vars)
like($face, qr/thejawnFaceSet\(svg, 'data-outfit', canvasOutfit\);/,
	'the canvas branch still updates data-outfit');
like($face, qr/canvasSetVar\('--thejawn-valence'/,
	'the canvas branch still updates --thejawn-valence');
like($face, qr/canvasSetVar\('--thejawn-blink'/,
	'the canvas branch still updates --thejawn-blink');
like($face, qr/thejawnFaceSet\(svg, 'data-mood', params\.mood\);/,
	'and data-mood');
like($face, qr/svg\.innerHTML = newSvg\.innerHTML;\n\tdelete svg\.__thejawnFaceMotion;/,
	'a swap installs fresh markup');
like($face, qr/if \(svg\.__thejawnCanvas\) \{ thejawnFaceCanvasRebuild\(svg\); \}\n\}/,
	'and a swap rebuilds the canvas model after reinstalling markup');
like($face, qr/^function thejawnFaceSwapAndMount\(svg, markup, effect, opts\)/m,
	'the swap-and-mount entry point stays');
like($face, qr/^function thejawnFaceCanvasSuspend\(svg\)/m,
	'an animated swap can suspend the canvas to show the SVG FX layer');
like($face, qr/^function thejawnFaceCanvasResume\(svg\)/m,
	'and resume it after the swap finishes');
like($face, qr/if \(canvasBox && canvasBox\.model && !canvasBox\.suspended\)/,
	'a suspended rig lets the live SVG paint path run');
like($face, qr/canvasSwitched = thejawnFaceCanvasSuspend\(svg\);/,
	'the swap suspends the canvas before the transition effects start');
like($face, qr/if \(canvasSwitched\) \{\n\t\t\tcanvasSwitched = false;\n\t\t\tthejawnFaceCanvasResume\(svg\);/,
	'and resume restores the canvas before reporting the swap done');
like($face, qr/box\.suspended = true;\n\tif \(box\.canvas\) \{ box\.canvas\.style\.visibility = 'hidden'; \}\n\t\/\* Inline 'visible' rather than clearing it[\s\S]*?\n\tif \(svg\.style\) \{ svg\.style\.visibility = 'visible'; \}\n\tif \(box\.params\) \{ thejawnFaceApply/,
	'a suspended canvas shows the svg theatre with inline visibility, overriding the pre-mount hide');
like($face, qr/if \(!svg\.__thejawnCanvas && svg\.style\) \{ svg\.style\.visibility = 'visible'; \}\n\topts = opts \|\| \{\};/,
	'the live-SVG fallback shows itself over the pre-mount hide');
like($face, qr/\t\t\/\* First frame in the same task that hid the SVG:[\s\S]*?\*\/\n\t\tdraw\(0\);\n\t\tlastDrawAt = nowMs\(\);\n\t\tstate\.raf = requestAnimationFrame\(frame\);/,
	'an active mount paints its first frame synchronously before the rAF loop starts');

# --- raster characters (image layers) ---------------------------------------
like($canvas, qr/^function thejawnCanvasImageEntry\(src\)/m, 'the canvas renderer loads and caches image layers');
like($canvas, qr/^function thejawnCanvasImageReady\(entry\)/m, 'and repaints the models that use a bitmap when it decodes');
like($canvas, qr/if \(tag === 'image'\) \{[\s\S]*?node\.type = 'image';/, 'an <image> compiles to an image node');
like($canvas, qr/if \(node\.type === 'image'\) \{[\s\S]*?ctx\.drawImage\(bitmap\.img, node\.image\.x, node\.image\.y, node\.image\.w, node\.image\.h\)/,
	'and paints with drawImage into its x/y/width/height box');
like($face, qr/model\.onImageReady = function \(\) \{\n\t\tif \(box\.params && !box\.suspended\) \{ thejawnFaceCanvasPaintFrame\(svg, null, null\); \}\n\t\};/,
	'the face repaints when a raster layer decodes');
like($cairo, qr/def _draw_image\(self, ctx, el, style\):/, 'the cairo renderer paints <image> layers');
like($cairo, qr/def _image_surface\(self, href\):/, 'from a data URI, an absolute path or asset_root');
unlike($cairo, qr/_SKIP_TAGS = frozenset\(\([^)]*"image"/s, 'and no longer skips images');

# --- the pre-mount hide ------------------------------------------------------
# Pages that can paint on a canvas hide the server-rendered rig from first
# paint (html.thejawn_canvas_ready), so the browser never rasterizes the SVG
# and then the canvas; the chat mini face stays visible.
my @hide_pages = (
	[ 'the manager layout', "$root/templates/layouts/manager.html.ep" ],
	[ 'the phone overlay', $overlay_ep ],
	[ 'the face demo', $demo_ep ],
);
for my $pair (@hide_pages) {
	my $label = $pair->[0];
	my $src = read_file($pair->[1]);
	like($src, qr/typeof Path2D === 'function' && c\.getContext && c\.getContext\('2d'\)[\s\S]*?document\.documentElement\.className \+= ' thejawn_canvas_ready'/,
		"$label marks a canvas-capable host before first paint");
	like($src, qr/html\.thejawn_canvas_ready svg\.thejawn-face:not\(\.thejawn_face_mini\) \{ visibility: hidden; \}/,
		"$label hides rig SVGs (not the chat mini face) until the canvas paints");
}

# --- page and bundle load order ---------------------------------------------
my $demo = read_file($demo_ep);
my $overlay = read_file($overlay_ep);
my $demo_canvas = index($demo, '/js/manager/persona_canvas.js');
my $demo_face = index($demo, '/js/manager/persona_face.js');
ok($demo_canvas >= 0 && $demo_face > $demo_canvas,
	'the face demo loads persona_canvas.js before persona_face.js');
my $overlay_canvas = index($overlay, '/js/manager/persona_canvas.js');
my $overlay_face = index($overlay, '/js/manager/persona_face.js');
my $overlay_comp = index($overlay, '/js/manager/companion_overlay.js');
ok($overlay_canvas >= 0 && $overlay_face > $overlay_canvas && $overlay_comp > $overlay_face,
	'the overlay loads persona_canvas.js, then persona_face.js, then companion_overlay.js');

my ($bundle) = $core =~ /our \@manager_bundle_files = qw\((.*?)\)\s*;/s;
ok(defined $bundle && length $bundle, 'the core bundle list is readable');
my $bundle_canvas = index($bundle // '', '/js/manager/persona_canvas.js');
my $bundle_face = index($bundle // '', '/js/manager/persona_face.js');
my $bundle_comp = index($bundle // '', '/js/manager/thejawn_companion.js');
ok($bundle_canvas >= 0, 'the bundle includes persona_canvas.js');
ok($bundle_canvas >= 0 && $bundle_face > $bundle_canvas,
	'the bundle loads persona_canvas.js before persona_face.js');
like($bundle // '', qr{/js/manager/persona_face\.js\s+(?:/js/manager/companion_placement_core\.js\s+)?/js/manager/thejawn_companion\.js},
	'the face module loads before the companion, with the shared placement core between them (t/777 pin)');
like($bundle // '', qr{/js/manager/companion_placement_core\.js\s+/js/manager/thejawn_companion\.js},
	'the shared placement core loads immediately before the companion');

# --- docs -------------------------------------------------------------------
like($guide, qr/^## Canvas backend$/m, 'the character guide has a Canvas backend section');
like($guide, qr/desktop\/jawnos_desktop\/face_cairo\.py/, 'it documents the GTK cairo counterpart');
like($guide, qr/ResizeObserver/, 'and canvas sizing');
like($guide, qr/IntersectionObserver/, 'and the offscreen pause');
like($guide, qr/Known limitations:/, 'and states the known limitations honestly');

# --- cairo desktop renderer files -------------------------------------------
like($cairo, qr/^def render_surface\(/m, 'face_cairo.py defines render_surface');
like($cairo, qr/^def mouth_lens_path\(/m, 'and the shared mouth lens formula');
like($cairo_test, qr/^class FaceCairoTest/m, 'the cairo test suite is present');
like($cairo_fixture, qr/<svg\b/, 'the froggoli fixture is an SVG');
like($cairo_fixture, qr/id="thejawn-body-path"/, 'and carries the rig contract ids');
like($cairo_fixture, qr/data-character="froggoli"/, 'and names its data character');

# --- node checks (sandbox + parse) ------------------------------------------
my $node = `command -v node 2>/dev/null`;
chomp $node if defined $node;
SKIP: {
	skip 'node is not installed', 3 unless $node && -x $node;

	my $check = `$node --check "$canvas_js" 2>&1`;
	is($? >> 8, 0, 'node --check parses persona_canvas.js') or diag($check);
	$check = `$node --check "$face_js" 2>&1`;
	is($? >> 8, 0, 'node --check parses persona_face.js') or diag($check);

	my $js = <<'JS';
var fs = require('fs'), vm = require('vm');
var canvasSrc = fs.readFileSync(process.argv[2], 'utf8');
var faceSrc = fs.readFileSync(process.argv[3], 'utf8');
var bad = [];
function check(cond, msg) { if (!cond) { bad.push(msg); } }

function makeSvg(withOwner) {
	var attrs = { 'data-mood': 'calm', 'data-character': 'jawn', 'data-default-outfit': 'plain' };
	var styleVals = {};
	var display = '';
	var svg = {
		parentNode: null, ownerDocument: null, isConnected: false,
		getAttribute: function (n) { return Object.prototype.hasOwnProperty.call(attrs, n) ? attrs[n] : null; },
		setAttribute: function (n, v) { attrs[n] = String(v); },
		removeAttribute: function (n) { delete attrs[n]; },
		querySelectorAll: function () { return []; },
		querySelector: function () { return null; },
		_attrs: attrs, _style: styleVals
	};
	Object.defineProperty(svg, 'style', {
		value: {
			get display() { return display; },
			set display(v) { display = v; },
			setProperty: function (n, v) { styleVals[n] = String(v); },
			getPropertyValue: function (n) { return styleVals[n] || ''; }
		}
	});
	if (withOwner) { svg.ownerDocument = withOwner; }
	return svg;
}

/* 1. the canvas probe is false without a document or a 2D context */
var s1 = {};
vm.createContext(s1);
vm.runInContext(canvasSrc, s1);
check(typeof s1.thejawnCanvasAvailable === 'function', 'thejawnCanvasAvailable is defined');
check(s1.thejawnCanvasAvailable() === false, 'thejawnCanvasAvailable is false without document');
s1.document = { createElement: function () { return {}; } };
check(s1.thejawnCanvasAvailable() === false, 'it is false when createElement has no getContext');
s1.document = { createElement: function () { return { getContext: function () { return null; } }; } };
check(s1.thejawnCanvasAvailable() === false, 'it is false when getContext returns null');

/* 2. persona_face alone on a fake svg with no parentNode: SVG fallback */
var s2 = {};
vm.createContext(s2);
vm.runInContext(faceSrc, s2);
var svg2 = makeSvg();
var state2 = s2.thejawnFaceMount(svg2, { mood: 'calm', outfit: 'plain', reducedMotion: true });
if (state2 && state2.stop) { state2.stop(); }
check(!svg2.__thejawnCanvas, 'a detached fake svg gets no canvas box');
check(svg2.style.visibility === 'visible', 'the SVG fallback overrides a pre-mount hide with inline visibility');
check(svg2._attrs['data-outfit'] === 'plain', 'the SVG path updates data-outfit');
check(svg2._attrs['data-mood'] === 'calm', 'the SVG path updates data-mood');
check(svg2._style['--thejawn-valence'] !== undefined, 'the SVG path sets the CSS custom property');

/* 3. both scripts loaded, fake svg with no parentNode still falls back */
var created = [];
var doc3 = {
	createElement: function (tag) {
		created.push(tag);
		if (tag === 'canvas') {
			return { getContext: function () { return {}; } };
		}
		return { style: {}, setAttribute: function () {}, appendChild: function () {}, className: '' };
	}
};
var s3 = { document: doc3 };
vm.createContext(s3);
vm.runInContext(canvasSrc, s3);
vm.runInContext(faceSrc, s3);
check(s3.thejawnCanvasAvailable() === true, 'the stub 2D canvas is available');
var svg3 = makeSvg();
var state3 = s3.thejawnFaceMount(svg3, { mood: 'playful', outfit: 'plain', reducedMotion: true });
if (state3 && state3.stop) { state3.stop(); }
check(!svg3.__thejawnCanvas, 'a fake svg without parentNode keeps the SVG path even when canvas exists');
check(svg3.style.visibility === 'visible', 'and it is shown over the pre-mount hide');
check(created.indexOf('span') < 0, 'no wrapper span is created when attach bails');
check(svg3._attrs['data-outfit'] === 'plain' && svg3._attrs['data-mood'] === 'playful',
	'the SVG path still applies through both scripts');

/* 4. a failed model build leaves the DOM untouched */
var parentOps = [];
var svg4 = makeSvg(doc3);
svg4.parentNode = {
	insertBefore: function () { parentOps.push('insertBefore'); },
	appendChild: function () { parentOps.push('appendChild'); }
};
s3.thejawnCanvasBuild = function () { throw new Error('broken model'); };
var state4 = s3.thejawnFaceMount(svg4, { mood: 'calm', outfit: 'plain', reducedMotion: true });
if (state4 && state4.stop) { state4.stop(); }
check(!svg4.__thejawnCanvas, 'a failed build leaves no canvas box');
check(svg4.style.visibility === 'visible', 'a failed build shows the live SVG over the pre-mount hide');
check(parentOps.length === 0, 'a failed build does not wrap or move the svg');
check(created.indexOf('span') < 0, 'a failed build creates no wrapper span');

if (bad.length) { console.log(bad.join('\n')); process.exit(1); }
console.log('ok');
JS
	my ($fh, $script_file) = tempfile(SUFFIX => '.js', UNLINK => 1);
	print $fh $js;
	close $fh;
	my $out = `$node "$script_file" "$canvas_js" "$face_js" 2>&1`;
	my $status = $? >> 8;
	is($status, 0, 'the node sandbox proves canvas availability and the DOM-untouched SVG fallback')
		or diag($out);
}

# --- Python parse + cairo desktop tests -------------------------------------
my $python = `command -v python3 2>/dev/null`;
chomp $python if defined $python;
SKIP: {
	skip 'python3 is not installed', 1 unless $python && -x $python;
	my $code = "import ast, sys; [ast.parse(open(p, encoding='utf-8').read(), p) for p in sys.argv[1:]]";
	my $out = `$python -c "$code" "$cairo_py" "$cairo_t" 2>&1`;
	is($? >> 8, 0, 'face_cairo.py and test_face_cairo.py parse as Python') or diag($out);
}
SKIP: {
	skip 'python3 is not installed', 2 unless $python && -x $python;
	my $probe = `$python -c "import cairo" 2>&1`;
	skip 'pycairo is not installed', 2 if ($? >> 8) != 0;
	my $out = `cd "$root" && "$python" desktop/tests/test_face_cairo.py 2>&1`;
	is($? >> 8, 0, 'the cairo desktop face tests pass') or diag($out);
	like($out, qr/^OK$/m, 'and report OK');
}

# --- headless-Chromium pixel smoke ------------------------------------------
my $chrome = '';
for my $name (qw(chromium chromium-browser google-chrome google-chrome-stable)) {
	my $path = `command -v $name 2>/dev/null`;
	chomp $path if defined $path;
	if (defined $path && length $path && -x $path) { $chrome = $path; last; }
}
SKIP: {
	skip 'chromium is not installed', 13 unless $chrome;

	my $template = read_file($face_ep);
	my $svg = Mojo::Template->new(autoescape => 1)->render($template);
	# Jawn's painted layers point at web-root PNGs; a file:// smoke page cannot
	# load those, so inline them as data URIs for the pixel check.
	$svg =~ s{href="/images/([^"]+?\.png)"}{
		my $rel = $1;
		my $path = "$root/public/images/$rel";
		-f $path ? 'href="data:image/png;base64,' . encode_base64(read_file($path), '') . '"' : $&
	}ge;
	my $smoke = <<'JS';
(function () {
	function report(obj) {
		var out = document.getElementById('canvas-smoke');
		if (out) { out.textContent = JSON.stringify(obj); }
	}
	try {
		var svg = document.querySelector('#stage svg');
		if (!svg) { report({ error: 'no svg' }); return; }
		/* The head rule hides the server-rendered rig from first paint. */
		var preHidden = getComputedStyle(svg).visibility === 'hidden';
		/* Active mount: its first frame must be painted synchronously, in the
		   same task that hid the SVG, before any requestAnimationFrame runs. */
		var state = thejawnFaceMount(svg, { mood: 'calm', outfit: 'plain' });
		var box = svg.__thejawnCanvas || null;
		var firstPaints = box ? box.paints : 0;
		if (state && state.stop) { state.stop(); }
		var canvas = box && box.canvas;
		var computedHidden = getComputedStyle(svg).visibility === 'hidden';
		/* A rig whose model cannot build keeps the live SVG and must win over
		   the head rule with inline visibility. */
		var svg2 = document.querySelector('#stage2 svg');
		thejawnCanvasBuild = function () { throw new Error('no model'); };
		var state2 = svg2 ? thejawnFaceMount(svg2, { mood: 'calm', outfit: 'plain', reducedMotion: true }) : null;
		if (state2 && state2.stop) { state2.stop(); }
		function frame() {
			var covered = 0, w = 0, h = 0;
			if (canvas) {
				w = canvas.width; h = canvas.height;
				if (w > 0 && h > 0) {
					var data = canvas.getContext('2d').getImageData(0, 0, w, h).data;
					for (var i = 3; i < data.length; i += 4) {
						if (data[i] > 8) { covered++; }
					}
				}
			}
			return { covered: covered, w: w, h: h };
		}
		var tries = 0;
		(function wait() {
			var f = frame();
			/* Painted layers decode asynchronously; wait for the bitmap to land
			   and repaint the still frame, as the raster smoke does. */
			if ((f.covered > 1000 && box && box.paints > 1) || ++tries > 60) {
				report({
					preHidden: preHidden,
					canvas: !!canvas,
					wrapper: !!(svg.parentNode && svg.parentNode.className === 'thejawn-face-canvas-host'),
					hidden: svg.style.visibility === 'hidden',
					computedHidden: computedHidden,
					firstPaints: firstPaints,
					paints: box ? box.paints : 0,
					covered: f.covered,
					w: f.w, h: f.h,
					outfit: svg.getAttribute('data-outfit'),
					mood: svg.getAttribute('data-mood'),
					fallbackVisible: !!(svg2 && !svg2.__thejawnCanvas && svg2.style.visibility === 'visible'
						&& getComputedStyle(svg2).visibility === 'visible')
				});
				return;
			}
			setTimeout(wait, 30);
		})();
	} catch (e) {
		report({ error: String(e && e.stack || e) });
	}
})();
JS
	my $html = '<!doctype html><html><head><meta charset="utf-8">'
			. '<script>(function(){try{var c=document.createElement("canvas");'
			. 'if(typeof Path2D==="function"&&c.getContext&&c.getContext("2d")){'
			. 'document.documentElement.className+=" thejawn_canvas_ready";}}catch(e){}})();</script>'
			. '<style>html.thejawn_canvas_ready svg.thejawn-face:not(.thejawn_face_mini) { visibility: hidden; }</style>'
			. '<style>'
			. 'html,body{margin:0;background:#fff}'
			. '#stage,#stage2{width:200px;height:240px}'
			. '#stage svg,#stage canvas,#stage2 svg{display:block;width:100%;height:100%}'
			. '</style></head><body>'
			. '<div id="stage">' . $svg . '</div>'
			. '<div id="stage2">' . $svg . '</div>'
			. '<pre id="canvas-smoke"></pre>'
			. '<script>' . $canvas . '</script>'
			. '<script>' . $face . '</script>'
			. '<script>' . $smoke . '</script>'
			. '</body></html>';
		my $dir = tempdir(CLEANUP => 1);
		my $page = "$dir/smoke.html";
		open my $fh, '>', $page or die "$page: $!\n";
		print $fh $html;
		close $fh;

		local $SIG{ALRM} = sub { die "chromium timed out\n" };
		alarm 30;
		my $out = eval {
			`"$chrome" --headless --disable-gpu --no-sandbox --disable-dev-shm-usage --hide-scrollbars --force-device-scale-factor=1 --window-size=400,480 --virtual-time-budget=3000 --dump-dom "file://$page" 2>/dev/null`;
		};
		my $timed_out = $@ ? 1 : 0;
		alarm 0;
		my $status = $? >> 8;
		my ($json) = defined($out) ? ($out =~ /<pre id="canvas-smoke">(.*?)<\/pre>/s) : ();
		ok(!$timed_out && defined($json), 'the headless Chromium smoke page reports a result')
			or diag("status=$status timeout=$timed_out " . substr(defined($out) ? $out : '', 0, 400));
		my $data = defined($json) ? eval { JSON::PP->new->decode($json) } : undef;
		ok(ref $data eq 'HASH', 'the smoke result is JSON')
			or diag(defined($json) ? $json : 'no JSON');
		my $d = ref $data eq 'HASH' ? $data : {};
		ok($d->{canvas} ? 1 : 0, 'the canvas backend attached in headless Chromium')
			or diag(JSON::PP->new->canonical->encode($d));
		ok($d->{wrapper} ? 1 : 0, 'the svg sits in the canvas host wrapper');
		ok($d->{hidden} ? 1 : 0, 'the svg is hidden inline');
		ok($d->{preHidden} ? 1 : 0, 'the head rule hides the server-rendered rig before mount');
		ok($d->{computedHidden} ? 1 : 0, 'the svg stays hidden once the canvas owns the paint');
		ok(($d->{firstPaints} || 0) == 1,
			'an active mount paints its first frame synchronously, before any rAF (' . ($d->{firstPaints} // 0) . ')');
		ok(($d->{paints} || 0) > 0, 'the canvas painted at least once (' . ($d->{paints} // 0) . ')');
		ok(($d->{covered} || 0) > 1000, 'the painted frame is non-blank (' . ($d->{covered} // 0) . ' covered px)');
		ok(($d->{w} || 0) > 0 && ($d->{h} || 0) > 0, 'the canvas has a backing size');
		ok(($d->{outfit} // '') eq 'plain' && ($d->{mood} // '') eq 'calm',
			'data-outfit and data-mood update on the svg');
		ok($d->{fallbackVisible} ? 1 : 0, 'a rig whose model cannot build shows its live SVG over the head rule');
	}

# --- headless-Chromium raster layer smoke ------------------------------------
SKIP: {
	skip 'chromium is not installed', 22 unless $chrome;

	my $png = sub {
		'data:image/png;base64,' . encode_base64(read_file("$root/public/images/characters/froggoli/$_[0]"), '');
	};
	my $base_uri = $png->('base.png');
	ok(length($base_uri) > 1000, 'the Froggoli raster base layer exists');
	my %raster_char = (
		id => 'froggoli-raster', name => 'Froggoli (painted)', style => 'raster',
		default_outfit => 'plain',
		palette => { body => '#7cbf3f', skin => '#dceb96', ink => '#141414', sclera => '#ffffff', accent => '#2f7d8c' },
		decor => qq{<image href="$base_uri" x="0" y="0" width="200" height="240"/>},
		clothes => { plain => '<g/>' },
		accessories => {},
		face => {
			eyes => {
				left => {
					clip => [55.5, 41.33, 10, 13.33], iris_clip => [55.5, 41.33, 8.83, 12.33], gaze => [2.5, 4.8],
					iris => '<image href="' . $png->('iris-left.png') . '" x="48.31" y="32.97" width="14.37" height="16.72"/>',
					lid => '<image id="thejawn-lid-left" data-lid-travel="27" href="' . $png->('lid-left.png') . '" x="45.33" y="27.67" width="20.33" height="27"/>',
				},
				right => {
					clip => [123.83, 42.5, 13.83, 14.67], iris_clip => [123.83, 42.5, 12.67, 13.5], gaze => [3.6, 4.5],
					iris => '<image href="' . $png->('iris-right.png') . '" x="113.93" y="32.6" width="19.8" height="19.8"/>',
					lid => '<image id="thejawn-lid-right" data-lid-travel="29.67" href="' . $png->('lid-right.png') . '" x="109.67" y="27.67" width="28" height="29.67"/>',
				},
			},
			mouth => {
				cx => 91, cy => 72.67, sx => 2.48, sy => 0.73,
				layer => '<image href="' . $png->('mouth-open.png') . '" x="38.33" y="46" width="105.33" height="54"/>',
			},
		},
		role => 'look-dev',
	);
	my $raster_tpl = read_file("$root/templates/persona/character.html.ep");
	my $raster_svg = Mojo::Template->new(vars => 1, auto_escape => 1)->render($raster_tpl, { character => \%raster_char });
	like($raster_svg // '', qr/data-style="raster"[\s\S]*id="thejawn-rig"[\s\S]*<image href="data:image\/png;base64,[\s\S]*id="thejawn-outfit"[\s\S]*id="thejawn-mouth-layer"/,
		'the character template renders a raster rig: data-style, base image, outfits under the face, mouth layer');
	unlike($raster_svg // '', qr/id="thejawn-(?:body|body-path|mouth-rim|mouth-fill|sclera-left|sclera-right|arms)"/,
		'and omits the vector body, mouth fill/rim, vector eye parts and arms');
	like($raster_svg // '', qr/data-mouth-sx="2\.48"[\s\S]*data-mouth-sy="0\.73"[\s\S]*data-gaze-range="2\.5 4\.8"[\s\S]*data-lid-travel="27"/,
		'and emits the character\'s own eye and mouth anchors');
	my %raster_arms_char = (%raster_char, arms => {
		left => { art => '<image href="' . $png->('base.png') . '" x="0" y="120" width="60" height="80"/>', pivot => '50 196', open => '80' },
		right => { art => '<image href="' . $png->('base.png') . '" x="140" y="120" width="60" height="80"/>', pivot => '150 196', open => '80' },
	});
	my $raster_arms_svg = Mojo::Template->new(vars => 1, auto_escape => 1)->render($raster_tpl, { character => \%raster_arms_char });
	like($raster_arms_svg // '', qr/id="thejawn-arms" data-arm-mode="raster"[\s\S]*id="thejawn-arm-left" data-arm-pivot="50 196" data-arm-open="80"[\s\S]*<image href="data:image\/png;base64,[\s\S]*id="thejawn-arm-right"/,
		'a raster character with arms.art emits painted arm layers with their pivots');
	unlike($raster_arms_svg // '', qr/<path d="M 58 166/, 'and no vector sleeve paths are drawn under them');

	my $raster_smoke = <<'JS';
(function () {
	function report(obj) {
		var out = document.getElementById('raster-smoke');
		if (out) { out.textContent = JSON.stringify(obj); }
	}
	try {
		var stage = document.getElementById('raster-stage');
		var svg = stage.querySelector('svg');
		var state = thejawnFaceMount(svg, { mood: 'calm', outfit: 'plain', reducedMotion: true });
		var box = svg.__thejawnCanvas || null;
		var canvas = box && box.canvas;
		function coveredPixels() {
			if (!canvas || !canvas.width || !canvas.height) { return 0; }
			var d = canvas.getContext('2d').getImageData(0, 0, canvas.width, canvas.height).data;
			var n = 0;
			for (var i = 3; i < d.length; i += 4) { if (d[i] > 8) { n++; } }
			return n;
		}
		function snap() {
			if (!canvas || !canvas.width || !canvas.height) { return null; }
			return canvas.getContext('2d').getImageData(0, 0, canvas.width, canvas.height).data;
		}
		function diff(a, b) {
			if (!a || !b || a.length !== b.length) { return -1; }
			var n = 0;
			for (var i = 0; i < a.length; i += 4) {
				if (Math.abs(a[i] - b[i]) + Math.abs(a[i + 1] - b[i + 1]) + Math.abs(a[i + 2] - b[i + 2]) + Math.abs(a[i + 3] - b[i + 3]) > 24) { n++; }
			}
			return n;
		}
		function withParams(base, patch, opts) {
			var p = {};
			for (var k in base) { p[k] = base[k]; }
			for (var j in patch) { p[j] = patch[j]; }
			thejawnFaceApply(svg, p, opts);
		}
		function finish() {
			var poses = { blinkDiff: 0, gazeDiff: 0, mouthDiff: 0, speakingDiff: 0, speakingRestDiff: 0 };
			try {
				var base = thejawnFaceState('calm', 0, {});
				var opts = { reducedMotion: true, outfit: 'plain' };
				thejawnFaceApply(svg, base, opts);
				var rest = snap();
				withParams(base, { blink: 1 }, opts);
				poses.blinkDiff = diff(rest, snap());
				withParams(base, {}, opts);
				withParams(base, { gaze: { x: 1, y: 0 } }, { reducedMotion: true, outfit: 'plain', gaze: { x: 1, y: 0 } });
				poses.gazeDiff = diff(rest, snap());
				withParams(base, {}, opts);
				withParams(base, { mouthAperture: 0.85, mouthCurve: 0.35, mouthClose: 0 }, opts);
				poses.mouthDiff = diff(rest, snap());
				withParams(base, {}, opts);
				thejawnFaceAnnounceSpeaking(true, 0, 'test');
				poses.speakingDiff = diff(rest, snap());
				thejawnFaceAnnounceSpeaking(false, 0, '');
				poses.speakingRestDiff = diff(rest, snap());
			} catch (e) { poses.error = String(e && e.message || e); }
			report({
				canvas: !!canvas,
				wrapper: !!(svg.parentNode && svg.parentNode.className === 'thejawn-face-canvas-host'),
				paints: box ? box.paints : 0,
				covered: coveredPixels(),
				style: svg.getAttribute('data-style'),
				noVectorFace: !stage.querySelector('use[id^="thejawn-body"]') && !stage.querySelector('ellipse[id^="thejawn-sclera"]') && !stage.querySelector('[id^="thejawn-arms"]') && !stage.querySelector('[id^="thejawn-mouth-rim"]'),
				outfits: stage.querySelectorAll('g[data-outfit]').length,
				svgImage: !!stage.querySelector('image'),
				gazeAnchors: stage.querySelectorAll('[data-gaze-range]').length,
				lidAnchors: stage.querySelectorAll('[data-lid-travel]').length,
				blinkDiff: poses.blinkDiff,
				gazeDiff: poses.gazeDiff,
				mouthDiff: poses.mouthDiff,
				speakingDiff: poses.speakingDiff,
				speakingRestDiff: poses.speakingRestDiff,
				poseError: poses.error || ''
			});
		}
		var tries = 0;
		(function wait() {
			if ((coveredPixels() > 1000 && box && box.paints > 1) || ++tries > 60) { finish(); return; }
			setTimeout(wait, 30);
		})();
	} catch (e) { report({ error: String(e && e.stack || e) }); }
})();
JS
	my $html = '<!doctype html><html><head><meta charset="utf-8"><style>'
			. 'html,body{margin:0;background:#fff}'
			. '#raster-stage{width:200px;height:240px}'
			. '#raster-stage svg,#raster-stage canvas{display:block;width:100%;height:100%}'
			. '</style></head><body>'
			. '<div id="raster-stage">' . ($raster_svg // '') . '</div>'
			. '<pre id="raster-smoke"></pre>'
			. '<script>' . $canvas . '</script>'
			. '<script>' . $face . '</script>'
			. '<script>' . $raster_smoke . '</script>'
			. '</body></html>';
	my $dir = tempdir(CLEANUP => 1);
	my $page = "$dir/raster.html";
	open my $rfh, '>', $page or die "$page: $!\n";
	print $rfh $html;
	close $rfh;
	local $SIG{ALRM} = sub { die "chromium timed out\n" };
	alarm 30;
	my $out = eval {
		`"$chrome" --headless --disable-gpu --no-sandbox --disable-dev-shm-usage --hide-scrollbars --force-device-scale-factor=1 --window-size=400,480 --virtual-time-budget=4000 --dump-dom "file://$page" 2>/dev/null`;
	};
	my $timed_out = $@ ? 1 : 0;
	alarm 0;
	my $status = $? >> 8;
	my ($rjson) = defined($out) ? ($out =~ /<pre id="raster-smoke">(.*?)<\/pre>/s) : ();
	ok(!$timed_out && defined($rjson), 'the raster smoke page reports a result')
		or diag("status=$status timeout=$timed_out " . substr(defined($out) ? $out : '', 0, 400));
	my $rd = defined($rjson) ? eval { JSON::PP->new->decode($rjson) } : undef;
	my $r = ref $rd eq 'HASH' ? $rd : {};
	ok($r->{canvas} ? 1 : 0, 'the raster rig attaches a canvas')
		or diag(JSON::PP->new->canonical->encode($r));
	ok($r->{wrapper} ? 1 : 0, 'and sits in the canvas host wrapper');
	ok(($r->{covered} || 0) > 1000, 'the <image> layer is decoded and painted onto the canvas (' . ($r->{covered} // 0) . ' covered px)');
	ok(($r->{paints} || 0) > 1, 'the decoded bitmap repainted the still frame (' . ($r->{paints} // 0) . ' paints)');
	ok(($r->{style} // '') eq 'raster', 'data-style reads raster');
	ok($r->{noVectorFace} ? 1 : 0, 'no vector body, eyes or arms are in the raster rig');
	ok(($r->{outfits} || 0) >= 1, 'the raster rig keeps the outfit group');
	ok($r->{svgImage} ? 1 : 0, 'the SVG keeps the <image> layer for the live fallback');
	ok(($r->{gazeAnchors} || 0) == 2 && ($r->{lidAnchors} || 0) == 2,
		'the raster eyes carry their own gaze ranges and lid travel (' . ($r->{gazeAnchors} // 0) . '/' . ($r->{lidAnchors} // 0) . ')');
	ok(($r->{blinkDiff} || 0) > 300, 'blink moves the lid layers over the eyes (' . ($r->{blinkDiff} // 0) . ' px)');
	ok(($r->{gazeDiff} || 0) > 60, 'gaze moves the iris layers within their clips (' . ($r->{gazeDiff} // 0) . ' px)');
	ok(($r->{mouthDiff} || 0) > 300, 'the scaled mouth lens opens the mouth interior (' . ($r->{mouthDiff} // 0) . ' px)')
		or diag('pose error: ' . ($r->{poseError} // ''));
	ok(($r->{speakingDiff} || 0) > 100, 'the speaking event moves the mouth while a character speaks (' . ($r->{speakingDiff} // 0) . ' px)');
	ok(($r->{speakingRestDiff} || 0) < ($r->{speakingDiff} || 0) / 2, 'and the mouth returns to rest when the speech ends (' . ($r->{speakingRestDiff} // 0) . ' vs ' . ($r->{speakingDiff} // 0) . ' px)');
}

# --- headless-Chromium semi-realistic blink smoke ----------------------------
# The Android overlay mounts this same canvas rig, so the semi-realistic
# Strawbeery (small eyes y58, lid travel ~8.5) must blink through it too,
# not only the wide-eyed raster fixture above.
SKIP: {
	skip 'chromium is not installed', 6 unless $chrome;

	my $semi_raw = read_file("$root/lib/JawnOS/Domain/Characters/realistic/strawbeery.json");
	my $semi = JSON::PP->new->utf8->decode($semi_raw);
	my $inline;
	$inline = sub {
		my ($v) = @_;
		if (ref $v eq 'HASH') { $_ = $inline->($_) for values %{$v}; return $v; }
		if (ref $v eq 'ARRAY') { $_ = $inline->($_) for @{$v}; return $v; }
		return $v unless defined $v && !ref $v;
		$v =~ s{href=(['"])/images/characters/strawbeery/semi-realistic/([^'"]+?\.png)\1}{
			my ($q, $file) = ($1, $2);
			my $path = "$root/public/images/characters/strawbeery/semi-realistic/$file";
			'href=' . $q . 'data:image/png;base64,' . encode_base64(read_file($path), '') . $q;
		}ge if $v =~ /semi-realistic/;
		return $v;
	};
	$inline->($semi);
	my $semi_tpl = read_file("$root/templates/persona/character.html.ep");
	my $semi_svg = Mojo::Template->new(vars => 1, auto_escape => 1)->render($semi_tpl, { character => $semi });
	my $semi_smoke = <<'JS';
(function () {
	function report(obj) { var out = document.getElementById('semi-smoke'); if (out) { out.textContent = JSON.stringify(obj); } }
	try {
		var stage = document.getElementById('semi-stage');
		var svg = stage.querySelector('svg');
		thejawnFaceMount(svg, { mood: 'calm', outfit: 'plain', reducedMotion: true });
		var box = svg.__thejawnCanvas || null;
		var canvas = box && box.canvas;
		function snap() { if (!canvas || !canvas.width) { return null; } return canvas.getContext('2d').getImageData(0, 0, canvas.width, canvas.height).data; }
		function diff(a, b) { if (!a || !b) { return -1; } var n = 0; for (var i = 0; i < a.length; i += 4) { if (Math.abs(a[i] - b[i]) + Math.abs(a[i + 1] - b[i + 1]) + Math.abs(a[i + 2] - b[i + 2]) > 24) { n++; } } return n; }
		function finish() {
			var base = thejawnFaceState('calm', 0, {});
			var opts = { reducedMotion: true, outfit: 'plain' };
			thejawnFaceApply(svg, base, opts);
			var rest = snap();
			var blinked = Object.assign({}, base); blinked.blink = 1;
			thejawnFaceApply(svg, blinked, opts);
			var blinkDiff = diff(rest, snap());
			var opened = Object.assign({}, base); opened.mouthAperture = 0.9; opened.mouthClose = 0;
			thejawnFaceApply(svg, opened, opts);
			report({ canvas: !!canvas, paints: box ? box.paints : 0, blinkDiff: blinkDiff,
				mouthDiff: diff(rest, snap()),
				lidAnchors: stage.querySelectorAll('[data-lid-travel]').length });
		}
		var tries = 0;
		(function wait() {
			var covered = 0;
			try { if (canvas && canvas.width) { var d = canvas.getContext('2d').getImageData(0, 0, canvas.width, canvas.height).data; for (var i = 3; i < d.length; i += 4) { if (d[i] > 8) { covered++; } } } } catch (e) { }
			if ((covered > 1000 && box && box.paints > 1) || ++tries > 60) { finish(); return; }
			setTimeout(wait, 30);
		})();
	} catch (e) { report({ error: String(e && e.stack || e) }); }
})();
JS
	my $html = '<!doctype html><html><head><meta charset="utf-8"><style>'
			. 'html,body{margin:0;background:#fff}'
			. '#semi-stage{width:200px;height:240px}'
			. '#semi-stage svg,#semi-stage canvas{display:block;width:100%;height:100%}'
			. '</style></head><body>'
			. '<div id="semi-stage">' . ($semi_svg // '') . '</div>'
			. '<pre id="semi-smoke"></pre>'
			. '<script>' . $canvas . '</script>'
			. '<script>' . $face . '</script>'
			. '<script>' . $semi_smoke . '</script>'
			. '</body></html>';
	my $dir = tempdir(CLEANUP => 1);
	my $page = "$dir/semi.html";
	open my $sfh, '>', $page or die "$page: $!\n";
	print $sfh $html;
	close $sfh;
	local $SIG{ALRM} = sub { die "chromium timed out\n" };
	alarm 30;
	my $out = eval {
		`"$chrome" --headless --disable-gpu --no-sandbox --disable-dev-shm-usage --hide-scrollbars --force-device-scale-factor=1 --window-size=400,480 --virtual-time-budget=4000 --dump-dom "file://$page" 2>/dev/null`;
	};
	my $timed_out = $@ ? 1 : 0;
	alarm 0;
	my ($sjson) = defined($out) ? ($out =~ /<pre id="semi-smoke">(.*?)<\/pre>/s) : ();
	ok(!$timed_out && defined($sjson), 'the semi-realistic smoke page reports a result')
		or diag("timeout=$timed_out");
	my $sd = defined($sjson) ? eval { JSON::PP->new->decode($sjson) } : undef;
	my $s = ref $sd eq 'HASH' ? $sd : {};
	ok($s->{canvas} ? 1 : 0, 'the semi-realistic rig attaches a canvas')
		or diag(JSON::PP->new->canonical->encode($s));
	ok(($s->{lidAnchors} || 0) == 2, 'its eyes carry their own lid travel (8.33/8.67)');
	ok(($s->{blinkDiff} || 0) > 30, 'blink moves the semi-realistic lid layers over the eyes (' . ($s->{blinkDiff} // 0) . ' px)')
		or diag(JSON::PP->new->canonical->encode($s));
	ok(($s->{mouthDiff} || 0) > 30, 'the semi-realistic mouth lens opens at its measured centre (' . ($s->{mouthDiff} // 0) . ' px)');
	ok(($s->{paints} || 0) > 1, 'the decoded semi-realistic layers repainted the still frame');
}

done_testing();

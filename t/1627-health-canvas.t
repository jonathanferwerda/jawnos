# tests-for: public/js/manager/health_canvas.js public/js/manager/health.js templates/apps/health.html.ep lib/JawnOS/Manager/Core1_tables_hooks.pm desktop/jawnos_desktop/health_cairo.py desktop/jawnos_desktop/face_cairo.py desktop/tests/test_health_cairo.py docs/guide-characters.md
# covers:    the Canvas2D backend for the Health body figure: the SVG stays
#            the layout anchor and keeps its hit ellipses, the art group is
#            painted on #health_body_canvas with computed styles, the SVG art
#            hides only when the canvas is active and stays visible as the
#            fallback; the bundle/chunk load order; the node sandbox fallback;
#            the native cairo renderer and desktop tests; a headless-Chromium
#            smoke that the canvas is non-blank and the hits still take clicks.

use strict;
use warnings;

use FindBin;
use lib "$FindBin::Bin/lib", "t/lib";
use Test::More;
use File::Slurp qw(read_file);
use File::Temp qw(tempdir tempfile);
use JSON::PP ();
use RepoSource qw(repo_root);

my $root = repo_root();
my $canvas_js = "$root/public/js/manager/health_canvas.js";
my $health_js = "$root/public/js/manager/health.js";
my $template = "$root/templates/apps/health.html.ep";
my $core_pm = "$root/lib/JawnOS/Manager/Core1_tables_hooks.pm";
my $cairo_py = "$root/desktop/jawnos_desktop/health_cairo.py";
my $face_cairo_py = "$root/desktop/jawnos_desktop/face_cairo.py";
my $cairo_test = "$root/desktop/tests/test_health_cairo.py";
my $guide_md = "$root/docs/guide-characters.md";

ok(-f $_, "the file exists: $_") for
	$canvas_js, $health_js, $template, $core_pm,
	$cairo_py, $face_cairo_py, $cairo_test, $guide_md;

my $canvas = read_file($canvas_js);
my $health = read_file($health_js);
my $page = read_file($template);
my $core = read_file($core_pm);
my $cairo = read_file($cairo_py);
my $guide = read_file($guide_md);

# --- browser source pins ----------------------------------------------------
like($canvas, qr/^function healthCanvasAvailable\(\)/m, 'the canvas probe is defined');
like($canvas, qr/^function healthCanvasAttach\(svg\)/m, 'the canvas attaches once beside the svg');
like($canvas, qr/^function healthCanvasPaint\(svg, now\)/m, 'the renderer paints a figure');
like($canvas, qr/^function healthCanvasPaintNode\(ctx, box, node\)/m, 'it traverses the art SVG nodes');
like($canvas, qr/getComputedStyle\(node\)/, 'it reads the computed style of each node');
like($canvas, qr/node\.classList\.contains\('health_glow'\)/, 'glows get their pulse on the canvas');
like($canvas, qr/healthCanvasPrefersReducedMotion/, 'reduced motion rests the glow');
like($canvas, qr/new ResizeObserver/, 'the canvas tracks host size');
like($canvas, qr/CanvasRenderingContext2D|getContext\('2d'\)/, 'and asks for a 2D context');
like($canvas, qr/health_canvas_on/, 'the SVG is marked when the canvas owns the paint');
like($canvas, qr/ctx\.filter = blurPx > 0/, 'the glow blur is drawn through the 2D context filter');
like($canvas, qr/^function healthCanvasApplyGaze\(svg, gx, gy\)/m, 'the canvas backend applies eye gaze from the data-gaze anchors');
like($canvas, qr/^function healthCanvasAim\(svg, px, py\)/m, 'it aims the eyes from a pointer');
like($canvas, qr/^function healthCanvasGazeReset\(svg\)/m, 'and resets them to centre');
like($canvas, qr/healthCanvasViewBox\(svg\)/, 'the pointer aim maps through the viewBox');
like($canvas, qr/svg\.querySelector\('\[data-gaze\]'\)/, 'anchoring on the first gaze dot for every figure and close-up');

like($health, qr/<g class="health_art">/, 'the figure art is wrapped in an art group');
like($health, qr/<g class="health_hits">/, 'the hit ellipses are wrapped in a hit group');
like($health, qr/healthCanvasPaint\(svg\[0\]\)/, 'every figure draw repaints the canvas');
like($health, qr/var art = svg\.find\('\.health_art'\)/, 'glows and markers are appended to the art group');
like($health, qr/health_body, #health_body_canvas/, 'the Guide pill stage hides the canvas with the body');
like($health, qr/^function healthEye\(g, side, cx, gaze\)/m, 'the figure draws cartoon eyes with gaze anchors');
like($health, qr/class="health_eye_white"/, 'with whites of the eye');
like($health, qr/'health_eye_iris'/, 'a blue-grey iris');
like($health, qr/'health_eye_pupil'/, 'a dark pupil');
like($health, qr/class="health_brow"/, 'cartoon brows');
like($health, qr/class="health_mouth"/, 'a friendly smile');
like($health, qr/data-gaze="' \+ name/, 'the iris, pupil and glints carry their eye');
like($health, qr/healthBodyGazeAim\(e\.clientX, e\.clientY\)/, 'pointer moves aim the body eyes');
like($health, qr/healthBodyGazeRest/, 'leaving the page or window rests them');
like($health, qr/shoulderHalf = Math\.max\(shoulderHalf, headRx \* 1\.05\)/, 'the cartoon head never outgrows the shoulders');
like($health, qr/^function healthGazeDot\(cls, name, bx, by, r, gx, gy, tx, ty\)/m, 'gaze dots are shared by the figure and close-ups');
like($health, qr/healthGazeDot\('health_eye_iris', 'left', 84, 100, 7, gx, gy, 5, 4\.5\)/, 'the head close-up eyes track the pointer');
like($health, qr/healthGazeDot\('health_eye_iris', 'close', 120, 108, 37, gx, gy, 22, 5\)/, 'the eye close-up tracks the pointer too');
like($health, qr/region\.art\(view, profile, look\)/, 'close-up art receives the current gaze');

like($page, qr/id="health_body_canvas"/, 'the template carries the sibling canvas');
like($page, qr/#health #health_body_canvas\s*\{[^}]*position:\s*absolute/s, 'the canvas sits over the stage');
like($page, qr/#health #health_body\.health_canvas_on \.health_art\s*\{\s*visibility:\s*hidden;/,
	'the SVG art hides only when the canvas is active');
like($page, qr/#health #health_body\s*\{[^}]*z-index:\s*2/s, 'the SVG hit layer stays above the canvas');
like($page, qr/#health \.health_eye_white\s*\{[^}]*fill:\s*#ffffff/s, 'the template styles the white of the eye');
like($page, qr/#health \.health_eye_iris\s*\{[^}]*fill:\s*#6f93a8/s, 'the iris is blue-grey');
like($page, qr/#health \.health_brow\s*\{/, 'the brows have their own rule');
like($page, qr/#health \.health_mouth\s*\{/, 'the smile has its own rule');
like($page, qr/#health \.health_shadow\s*\{/, 'the feet cast a soft shadow');
like($page, qr/#health \.health_hair_glint\s*\{/, 'the hair has a highlight');

my ($bundle) = $core =~ /our \@manager_bundle_files = qw\((.*?)\)\s*;/s;
ok(defined $bundle && length $bundle, 'the core bundle list is readable');
my $bundle_canvas = index($bundle // '', '/js/manager/health_canvas.js');
my $bundle_health = index($bundle // '', '/js/manager/health.js');
ok($bundle_canvas >= 0 && $bundle_health > $bundle_canvas,
	'the bundle loads health_canvas.js before health.js');
my ($chunk) = $core =~ /^\thealth\s*=>\s*\[qw\((.*?)\)\],/m;
my $chunk_canvas = index($chunk // '', '/js/manager/health_canvas.js');
my $chunk_health = index($chunk // '', '/js/manager/health.js');
ok($chunk_canvas >= 0 && $chunk_health > $chunk_canvas,
	'the Health lazy chunk loads health_canvas.js before health.js');

# --- docs -------------------------------------------------------------------
like($guide, qr/Health body figure|health_canvas\.js/, 'the character guide documents the Health canvas backend');
like($guide, qr/health_cairo\.py/, 'and its cairo counterpart');

# --- cairo source pins ------------------------------------------------------
like($cairo, qr/^def figure_svg\(/m, 'health_cairo.py builds the figure SVG');
like($cairo, qr/^def render_surface\(/m, 'health_cairo.py defines render_surface');
like($cairo, qr/^HEALTH_STYLE_MAP = \{/m, 'and carries the Health CSS style map');
like($cairo, qr/from \. import face_cairo/, 'it delegates SVG painting to face_cairo');
like($cairo, qr/^def health_eye\(g, side, cx, gaze\):/m, 'health_cairo.py draws the same cartoon eye');
like($cairo, qr/gaze=state\.get\("gaze"\) or state\.get\("look"\)/, 'and takes a gaze from render_surface state');
like(read_file($face_cairo_py), qr/def _draw_text\(self, ctx, el, style\):/,
	'face_cairo paints text for the marker counts');
like(read_file($face_cairo_py), qr/self\.style_map = \{\}/,
	'face_cairo accepts a CSS class style map');

# --- node parse and fallback ------------------------------------------------
my $node = `command -v node 2>/dev/null`;
chomp $node if defined $node;
SKIP: {
	skip 'node is not installed', 4 unless $node && -x $node;
	my $check = `$node --check "$canvas_js" 2>&1`;
	is($? >> 8, 0, 'node --check parses health_canvas.js') or diag($check);
	$check = `$node --check "$health_js" 2>&1`;
	is($? >> 8, 0, 'node --check parses health.js') or diag($check);

	my $js = <<'JS';
var fs = require('fs'), vm = require('vm');
var src = fs.readFileSync(process.argv[2], 'utf8');
var bad = [];
function check(cond, msg) { if (!cond) { bad.push(msg); } }
var ctx = {};
vm.createContext(ctx);
vm.runInContext(src, ctx);
check(typeof ctx.healthCanvasAvailable === 'function', 'the availability probe exists');
check(ctx.healthCanvasAvailable() === false, 'it is false without a document');
ctx.Path2D = function () {};
ctx.document = { createElement: function () { return {}; } };
check(ctx.healthCanvasAvailable() === false, 'it is false when a canvas has no getContext');
ctx.document = { createElement: function () { return { getContext: function () { return null; } }; } };
check(ctx.healthCanvasAvailable() === false, 'it is false when getContext returns null');
ctx.document = { createElement: function () { return { getContext: function () { return {}; } }; } };
check(ctx.healthCanvasAvailable() === true, 'it is true with Path2D and a 2D context');
var detached = { classList: { contains: function () { return false; }, add: function () { bad.push('class added'); } } };
check(ctx.healthCanvasPaint(detached) === false, 'a detached figure keeps the SVG fallback');
function fakeNode(cx, cy, rx, ry) {
	var attrs = { 'data-base-cx': String(cx), 'data-base-cy': String(cy),
		'data-gaze-range-x': String(rx), 'data-gaze-range-y': String(ry),
		'cx': String(cx), 'cy': String(cy) };
	return {
		getAttribute: function (k) { return Object.prototype.hasOwnProperty.call(attrs, k) ? attrs[k] : null; },
		setAttribute: function (k, v) { attrs[k] = String(v); },
		attrs: attrs
	};
}
var eyes = [fakeNode(101, 45, 1.7, 2), fakeNode(119, 45, 1.7, 2)];
var fakeSvg = { querySelectorAll: function (sel) { return sel === '[data-gaze]' ? eyes : []; } };
check(ctx.healthCanvasApplyGaze(fakeSvg, 2, -2) === 2, 'gaze touches every data-gaze dot');
check(Math.abs(+eyes[0].attrs.cx - 102.7) < 0.001 && Math.abs(+eyes[0].attrs.cy - 43) < 0.001,
	'gaze clamps to -1..1 and slides each dot by its range');
check(Math.abs(+eyes[1].attrs.cx - 120.7) < 0.001, 'both eyes slide the same way');
ctx.healthCanvasApplyGaze(fakeSvg, 0, 0);
check(+eyes[0].attrs.cx === 101 && +eyes[0].attrs.cy === 45, 'centre gaze restores the base position');
var fs2 = require('fs'), vm2 = require('vm');
var hctx = { document: {}, window: {}, console: console };
hctx.$ = function () { return { on: function () {}, length: 0, each: function () {} }; };
hctx.$.each = function (arr, fn) { if (Array.isArray(arr)) { arr.forEach(function (v, i) { fn(i, v); }); } };
vm2.createContext(hctx);
vm2.runInContext(fs2.readFileSync(process.argv[3], 'utf8'), hctx);
var prof = { height_cm: 175, weight_kg: 75, age: 40, sex: 'neutral' };
var front = hctx.healthFigure(prof, 'front', [], { x: 1, y: 0 });
var centre = hctx.healthFigure(prof, 'front', [], { x: 0, y: 0 });
var back = hctx.healthFigure(prof, 'back', [], { x: 1, y: 0 });
check(front.indexOf('health_eye_white') >= 0 && front.indexOf('health_eye_iris') >= 0
	&& front.indexOf('health_eye_pupil') >= 0 && front.indexOf('health_brow') >= 0
	&& front.indexOf('health_mouth') >= 0, 'the whole-body figure carries the cartoon face');
check(back.indexOf('health_eye_white') < 0, 'the back view has no eyes');
check(front.indexOf('cx="102.7"') >= 0 && centre.indexOf('cx="101"') >= 0,
	'healthFigure places the iris at its base plus the gaze offset');
check(front.indexOf('data-gaze="left"') >= 0 && front.indexOf('data-gaze="right"') >= 0,
	'and tags both eyes for the pointer');
var narrow = hctx.healthGeom({ height_cm: 150, weight_kg: 45, sex: 'female', age: 20 });
check(narrow.shoulderHalf >= narrow.headRx * 1.05 - 0.001,
	'the cartoon head is never wider than the shoulders');
check(narrow.headRx > 20 && narrow.headRx < 24, 'the tuned head is round but not oversized');
check(Math.abs(hctx.healthGeom(prof).headRy - 21) < 0.001, 'the normal head stays near its tuned height');
var headArt = hctx.healthDetailRegions.head.art('front', prof, { x: 1, y: 0 });
var eyeArt = hctx.healthDetailRegions.eye_left.art('front', prof, { x: -1, y: 0 });
var headCentre = hctx.healthDetailRegions.head.art('front', prof, { x: 0, y: 0 });
check(headArt.indexOf('data-gaze="left"') >= 0 && headArt.indexOf('cx="89"') >= 0
	&& headCentre.indexOf('cx="84"') >= 0, 'the head close-up eyes slide with the gaze');
check(eyeArt.indexOf('data-gaze="close"') >= 0 && eyeArt.indexOf('cx="98"') >= 0
	&& eyeArt.indexOf('cx="109"') >= 0, 'the eye close-up iris, pupil and glints slide with the gaze');
if (bad.length) { console.log(bad.join('\n')); process.exit(1); }
console.log('ok');
JS
	my ($fh, $script_file) = tempfile(SUFFIX => '.js', UNLINK => 1);
	print $fh $js;
	close $fh;
	my $out = `$node "$script_file" "$canvas_js" "$health_js" 2>&1`;
	is($? >> 8, 0, 'the node sandbox proves availability and the detached fallback') or diag($out);
}

# --- Python parse + cairo tests --------------------------------------------
my $python = `command -v python3 2>/dev/null`;
chomp $python if defined $python;
SKIP: {
	skip 'python3 is not installed', 1 unless $python && -x $python;
	my $code = "import ast, sys; [ast.parse(open(p, encoding='utf-8').read(), p) for p in sys.argv[1:]]";
	my $out = `$python -c "$code" "$cairo_py" "$face_cairo_py" "$cairo_test" 2>&1`;
	is($? >> 8, 0, 'health_cairo.py, face_cairo.py and test_health_cairo.py parse') or diag($out);
}
SKIP: {
	skip 'python3 is not installed', 2 unless $python && -x $python;
	skip 'pycairo is not installed', 2 if (`$python -c "import cairo" 2>&1` && $?);
	my $out = `cd "$root" && "$python" desktop/tests/test_health_cairo.py 2>&1`;
	is($? >> 8, 0, 'the cairo health renderer tests pass') or diag($out);
	like($out, qr/^OK$/m, 'and report OK');
}

# --- headless-Chromium pixel + hit smoke ------------------------------------
my $chrome = '';
for my $name (qw(chromium chromium-browser google-chrome google-chrome-stable)) {
	my $path = `command -v $name 2>/dev/null`;
	chomp $path if defined $path;
	if (defined $path && length $path && -x $path) { $chrome = $path; last; }
}
SKIP: {
	skip 'chromium is not installed', 13 unless $chrome;
	my $smoke = <<'JS';
(function () {
	function report(obj) {
		var out = document.getElementById('canvas-smoke');
		if (out) { out.textContent = JSON.stringify(obj); }
	}
	try {
		var svg = document.getElementById('health_body');
		var ok = healthCanvasPaint(svg);
		var canvas = document.getElementById('health_body_canvas');
		var covered = 0, w = canvas ? canvas.width : 0, h = canvas ? canvas.height : 0;
		if (canvas && w > 0 && h > 0) {
			var data = canvas.getContext('2d').getImageData(0, 0, w, h).data;
			for (var i = 3; i < data.length; i += 4) { if (data[i] > 8) { covered++; } }
		}
		var art = svg.querySelector('.health_art');
		var hit = svg.querySelector('.health_hit');
		var clicked = 0;
		if (hit) { hit.addEventListener('click', function () { clicked++; }); hit.dispatchEvent(new MouseEvent('click', { bubbles: true })); }
		function sums() {
			var sum = 0;
			if (canvas && w > 0 && h > 0) {
				var data = canvas.getContext('2d').getImageData(0, 0, w, h).data;
				for (var i = 0; i < data.length; i += 4) { sum += data[i] + data[i + 1] + data[i + 2] + data[i + 3]; }
			}
			return sum;
		}
		var iris = svg.querySelector('[data-gaze]');
		var before = sums();
		var aimed = healthCanvasGazeSet(svg, 1, 0);
		var moved = iris ? Number(iris.getAttribute('cx')) : 0;
		var after = sums();
		var reset = healthCanvasGazeReset(svg);
		var back = iris ? Number(iris.getAttribute('cx')) : 0;
		var rect = svg.getBoundingClientRect();
		var aimedByPointer = healthCanvasAim(svg, rect.right + 200, rect.bottom);
		var aimX = iris ? Number(iris.getAttribute('cx')) : 0;
		var aimY = iris ? Number(iris.getAttribute('cy')) : 0;
		report({
			ok: !!ok, canvas: !!canvas, w: w, h: h, covered: covered,
			painted: svg.classList.contains('health_canvas_on'),
			artHidden: art ? getComputedStyle(art).visibility === 'hidden' : false,
			hitVisible: hit ? getComputedStyle(hit).visibility === 'visible' : false,
			hitPointer: hit ? getComputedStyle(hit).pointerEvents : '',
			clicked: clicked,
			aimed: !!aimed, moved: moved, after: after, before: before,
			reset: !!reset, back: back,
			aimedByPointer: !!aimedByPointer, aimX: aimX, aimY: aimY
		});
	} catch (e) { report({ error: String(e && e.stack || e) }); }
})();
JS
	my $html = '<!doctype html><html><head><meta charset="utf-8"><style>'
		. '#health{width:220px;height:460px;position:relative}'
		. '#health #health_body{position:relative;z-index:2;display:block;width:100%;height:100%}'
		. '#health #health_body_canvas{position:absolute;inset:0;z-index:1;display:block;width:100%;height:100%;pointer-events:none}'
		. '#health #health_body.health_canvas_on .health_art{visibility:hidden}'
		. '#health .health_figure{fill:#ffe3c2;stroke:#2a3a33;stroke-width:3.2;stroke-linejoin:round;stroke-linecap:round}'
		. '#health .health_eye_white{fill:#ffffff;stroke:#2a3a33;stroke-width:1.8}'
		. '#health .health_eye_iris{fill:#6f93a8;stroke:#2a3a33;stroke-width:1.2}'
		. '#health .health_hit{fill:transparent;pointer-events:all}'
		. '</style></head><body><div id="health">'
		. '<canvas id="health_body_canvas" class="health_body_canvas" aria-hidden="true"></canvas>'
		. '<svg id="health_body" viewBox="0 0 220 460" preserveAspectRatio="xMidYMid meet">'
		. '<g class="health_art"><defs><filter id="health_blur" x="-60%" y="-60%" width="220%" height="220%"><feGaussianBlur stdDeviation="7"></feGaussianBlur></filter></defs>'
		. '<ellipse class="health_eye_white" cx="110" cy="90" rx="8" ry="8"></ellipse>'
		. '<circle class="health_eye_iris" data-gaze="left" data-base-cx="110" data-base-cy="90" data-gaze-range-x="1.7" data-gaze-range-y="2" cx="110" cy="90" r="4"></circle>'
		. '<circle class="health_glow" cx="110" cy="120" r="20" fill="#e23b3b" filter="url(#health_blur)"></circle>'
		. '</g><g class="health_hits"><ellipse class="health_hit" data-zone="head" cx="110" cy="120" rx="30" ry="30"></ellipse></g>'
		. '</svg></div><pre id="canvas-smoke"></pre>'
		. '<script>' . $canvas . '</script><script>' . $smoke . '</script></body></html>';
	my $dir = tempdir(CLEANUP => 1);
	my $file = "$dir/health-canvas-smoke.html";
	open my $fh, '>', $file or die "$file: $!\n";
	print $fh $html;
	close $fh;

	local $SIG{ALRM} = sub { die "chromium timed out\n" };
	alarm 30;
	my $out = eval {
		`"$chrome" --headless --disable-gpu --no-sandbox --disable-dev-shm-usage --hide-scrollbars --force-device-scale-factor=1 --window-size=260,480 --virtual-time-budget=2000 --dump-dom "file://$file" 2>/dev/null`;
	};
	my $timed_out = $@ ? 1 : 0;
	alarm 0;
	my $status = $? >> 8;
	my ($json) = defined($out) ? ($out =~ /<pre id="canvas-smoke">(.*?)<\/pre>/s) : ();
	ok(!$timed_out && defined($json), 'the headless Chromium smoke page reports a result')
		or diag("status=$status timeout=$timed_out " . substr(defined($out) ? $out : '', 0, 400));
	my $d = defined($json) ? eval { JSON::PP->new->decode($json) } : {};
	$d = {} unless ref $d eq 'HASH';
	ok($d->{ok} && $d->{canvas}, 'the canvas backend attached and painted in headless Chromium')
		or diag(JSON::PP->new->canonical->encode($d));
	ok(($d->{w} || 0) > 0 && ($d->{h} || 0) > 0, 'the canvas has a backing size');
	ok(($d->{covered} || 0) > 1000, 'the painted frame is non-blank (' . ($d->{covered} // 0) . ' px)');
	ok($d->{painted}, 'the SVG is marked health_canvas_on');
	ok($d->{artHidden}, 'the SVG art is hidden once the canvas owns the paint');
	ok($d->{hitVisible}, 'the SVG hit layer stays visible');
	ok(($d->{hitPointer} // '') eq 'all', 'the hit layer keeps pointer events');
	ok(($d->{clicked} || 0) == 1, 'a hit still receives a click');
	ok($d->{aimed} && abs(($d->{moved} || 0) - 111.7) < 0.01,
		'pointer gaze slides the eye dot inside the white');
	ok($d->{reset} && abs(($d->{back} || 0) - 110) < 0.01, 'gaze reset returns it to centre');
	ok(($d->{after} || 0) != ($d->{before} || 0), 'the canvas repaints when the eyes move');
	ok($d->{aimedByPointer} && ($d->{aimX} || 0) > 111 && ($d->{aimY} || 0) > 91,
		'healthCanvasAim anchors on the gaze dot and aims the eyes at the pointer');
}

done_testing();

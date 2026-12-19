# tests-for: public/js/manager/timelineprinter.js public/js/manager/taskbar.js
# covers:    the timeline's occurrence mark is the printer family's mark - the
#            appointment colour in a disc with an ink edge whose width follows
#            the Misc Button Border - with the icon's ink scaled to fill that
#            disc, so no ring of colour is left between the icon and the edge.

use strict;
use warnings;

use FindBin;
use lib "$FindBin::Bin/lib", "t/lib";
use Test::More;
use File::Slurp qw(read_file);
use File::Temp qw(tempfile);
use JSON::PP qw(decode_json);
use RepoSource;

my $root = repo_root();
my $src  = read_file("$root/public/js/manager/timelineprinter.js");

# --- the mark matches the other printers ------------------------------------
# calendar, clockface and continent all fill the occurrence with the app's
# colour and outline it in ink; the timeline was the one that inverted the two.
like($src, qr/jawnosTextureFillCircle\(ctx, x, rowY, dotRadius, colour, darkTheme\)/,
	'the occurrence is filled with the appointment colour');
like($src, qr/ctx\.strokeStyle = ink;\s*\n\s*ctx\.lineWidth = dotRing;\s*\n\s*ctx\.beginPath\(\);\s*\n\s*ctx\.arc\(x, rowY, dotRadius/,
	'and edged in ink, the family grammar');
unlike($src, qr/ctx\.fillStyle = ink;/,
	'no data mark is filled with ink any more');

# --- the ghost wears the same mark, faded -----------------------------------
like($src, qr/jawnosTextureFillCircle\(ctx, gx, rowY, dotRadius, colour, darkTheme\)/,
	'a ghost is the same colour disc');
like($src, qr/ctx\.strokeStyle = ink;\s*\n\s*ctx\.lineWidth = dotRing;\s*\n\s*ctx\.beginPath\(\);\s*\n\s*ctx\.arc\(gx, rowY, dotRadius/,
	'with the same ink edge');

# --- the icon fills the disc ------------------------------------------------
# Icon sets are one of two shapes: every set but outline wraps the glyph in a
# square plate, and outline draws it bare, while all leave a transparent margin.
# The printer measures the opaque pixels once: the bounds are cropped to, and
# the longest side is scaled to the dot's own square, so the plate or the bare
# glyph covers the disc up to the edge and no ring of the appointment colour is
# left inside it. The clip rounds whatever runs past the circle.
my ($radius) = $src =~ /var dotRadius = (\d+);/;
my ($icon)   = $src =~ /var dotIcon = (\d+);/;
ok(defined $radius && defined $icon, 'the disc and icon box sizes were read');
cmp_ok($radius, '>=', 19, 'the disc is big enough for a legible icon');
cmp_ok($icon, '>=', 34, 'the icon is given a large box to fill');

# the edge is the Misc Button Border width, shared with the clothesline and
# every pressed control; the clip is derived from it so the ink still meets it
like($src, qr/var dotRing = \(typeof jawnosButtonBorderWidth == 'function'\) \? jawnosButtonBorderWidth\(\) : 2;/,
	'the ink edge follows the Button Border width');
like($src, qr/dotRing = Math\.max\(dotRing, 2\);/,
	'the crisp ring keeps at least the default width');
like($src, qr/var dotIconClip = dotRadius \+ \(dotRing \/ 2\);/,
	'the icon tucks under the edge so the ring can cap its rim');

# the dot's ring is always drawn: the theme's halo, or a light/dark one from
# the ink when the theme carries none
like($src, qr/if \(!halo && typeof jawnosInkHalo == 'function'\) \{ halo = jawnosInkHalo\(ink\); \}/,
	'a missing theme halo falls back to a light/dark ring');
like($src, qr/if \(!halo\) \{ halo = ink; \}/,
	'and the ring is never left out entirely');

# the icon's opaque ink is measured once it loads: its bounds, cropped to
like($src, qr/icon\.ink = iconInk\(icon\.img\)/, 'the icon is measured for its opaque ink');
like($src, qr/getImageData\(0, 0, probe, probe\)/, 'the measurement reads the icon\'s pixels');
like($src, qr/ctx\.drawImage\(icon\.img, icon\.ink\.x, icon\.ink\.y, icon\.ink\.w, icon\.ink\.h,/,
	'the drawn ink is cropped to those bounds');

# the ink's longest side spans the dot's square, so the icon fills it; the clip
# rounds whatever runs past the circle, and no per-set fit is left to gap
like($src, qr/var scale = \(roundRadius \* 2\) \/ Math\.max\(icon\.ink\.w, icon\.ink\.h\);/,
	'the ink is scaled so its longest side spans the dot');
like($src, qr/var w = icon\.ink\.w \* scale;/, 'and both sides take that scale');
unlike($src, qr/iconPlated/, 'no set-specific fit is left, so no set leaves a ring');
unlike($src, qr/ink\.maxr|ink\.inr/, 'the furthest-point and nearest-edge fits are gone');
like($src, qr/ctx\.arc\(x \+ \(size \/ 2\), y \+ \(size \/ 2\), roundRadius, 0, \(Math\.PI \* 2\)\);\s*\n\s*ctx\.clip\(\);/,
	'the ink is clipped to the round radius before it is drawn');
like($src, qr/if \(after\) \{ after\(\); \}/,
	'the caller may lay a mark over the icon after it draws');
like($src, qr/pseudoGenerator\(appts, dotType, x - \(dotIcon \/ 2\), rowY - \(dotIcon \/ 2\), dotIcon, dotIconClip, function\(\)\{.*?ctx\.arc\(x, rowY, dotRadius, 0, \(Math\.PI \* 2\)\);\s*\n\s*ctx\.stroke\(\);.*?\}\);/s,
	'the icon is drawn, then the ink ring is stroked over its edge');

# --- the ring glows, and the words stand clear of it ------------------------
# a soft radial glow in the appointment's colour sits outside the ring; the
# row's name starts past the glow rather than inside the halo
like($src, qr/var glowReach = 12;/, 'the glow has a fixed, soft reach');
like($src, qr/var timelineGlow = function\(cx, cy, colour, alpha\) \{.*?createRadialGradient\(cx, cy, dotEdge, cx, cy, dotEdge \+ glowReach\)/s,
	'it fades from the ring outward in the appointment colour');
like($src, qr/timelineGlow\(x, rowY, colour\);/, 'the occurrence wears it');
like($src, qr/timelineGlow\(gx, rowY, colour, 0\.12\);/, 'a ghost wears a fainter one');
like($src, qr/var labelX = x \+ dotEdge \+ 14;/, 'the name starts past the glow, not inside the halo');

# the slider previews live: the repaint hook redraws the timeline too
my $taskbar = read_file("$root/public/js/manager/taskbar.js");
like($taskbar, qr/function jawnosButtonBorderRepaint\(\).*?timelinePrinter\(appts\)/s,
	'a width change repaints the timeline');

# --- the rail is a background guide -----------------------------------------
# the vertical line the rows hang from stays faint: 30% opacity, halo included,
# so a dot or a band crossing it remains the loudest mark.
like($src, qr/function jawnosTimelineRail\b.*?ctx\.save\(\);\s*\n\s*ctx\.globalAlpha = 0\.3;.*?ctx\.strokeStyle = rail;/s,
	'the timeline rail is drawn at 30% opacity');

# --- the band is untouched --------------------------------------------------
like($src, qr/jawnosTextureStroke\(ctx, colour, darkTheme, bandHeight\)/,
	'the span still wears the appointment colour as a textured band');

# --- an unchanged repaint is skipped, and the canvas is not resized -------
# The appointment poll can land with the same rows, theme and box; a full
# clear/redraw and a width/height assignment (which clears the backing store)
# are both wasted then. A lost store still repaints, and data, theme or size
# changes are not skipped.
like($src, qr/function timelinePrintSignature\(appts, scope\)/, 'the timeline has a signature over its drawn inputs');
like($src, qr/if \(paint_key === timeline_paint_key\s*\n\s*&& canvas\.width == canvasWidth && canvas\.height == canvasHeight\) \{ return; \}/,
	'an unchanged key with an intact backing store leaves the canvas alone');
like($src, qr/if \(canvas\.width != canvasWidth\) \{ canvas\.width = canvasWidth; \}/,
	'the backing width is assigned only when it moves');
like($src, qr/if \(canvas\.height != canvasHeight\) \{ canvas\.height = canvasHeight; \}/,
	'and the height only when it moves');

my $node_bin = `command -v node 2>/dev/null`;
chomp $node_bin if defined $node_bin;
if ($node_bin && -x $node_bin) {
	my ($fh, $harness) = tempfile(SUFFIX => '.js', UNLINK => 1);
	print $fh <<'JS';
const fs = require('fs'), vm = require('vm');
const src = fs.readFileSync(process.argv[2], 'utf8');
let clears = 0, resizes = 0, headers = 0;
let viewW = 1000;
let ink = '#000';
let cw = 1000, ch = 800;
const canvas = { style: { height: '800px' } };
Object.defineProperty(canvas, 'width', { get() { return cw; }, set(v) { cw = v; resizes++; } });
Object.defineProperty(canvas, 'height', { get() { return ch; }, set(v) { ch = v; resizes++; } });
const ctx = {
	save() {}, restore() {}, clearRect() { clears++; }, beginPath() {},
	moveTo() {}, lineTo() {}, stroke() {}, arc() {}, fill() {},
	createRadialGradient() { return { addColorStop() {} }; },
	measureText() { return { width: 10 }; }
};
ctx.canvas = canvas;
canvas.getContext = function () { return ctx; };
const windowObj = { height: 800 };
function each(o, fn) {
	if (Array.isArray(o)) { for (let i = 0; i < o.length; i++) { if (fn(i, o[i]) === false) { break; } } }
	else { for (const k in o) { if (Object.prototype.hasOwnProperty.call(o, k)) { if (fn(k, o[k]) === false) { break; } } } }
}
function jq(sel) {
	if (sel === windowObj) { return { height: () => 800 }; }
	if (sel === '#background') { return { width: () => viewW }; }
	if (sel === '#timeline') { return { show() {}, height() {} }; }
	return { show() {}, width() { return viewW; }, height() { return 800; }, css() {} };
}
jq.each = each;
jq.grep = function (a, fn) { return (a || []).filter(fn); };
const sandbox = {
	window: windowObj,
	document: { getElementById(id) { return id === 'timeline' ? canvas : null; } },
	$: jq, jQuery: jq,
	localStorage: { getItem(k) { return k === 'scope' ? 's' : ''; } },
	headerHeight: 0, clothesLineHeight: 40, appPosition: [],
	Math, parseFloat, parseInt, isFinite, Object, String, Number, Array, Date, console,
	headerPrinter() { headers++; },
	jawnosInk() { return '#000'; },
	jawnosInkHalo() { return 'rgba(255,255,255,.6)'; },
	jawnosPrinterInk() { return ink; },
	jawnosDeskDark() { return false; },
	jawnosPrinterLine() { return '#456'; },
	jawnosPrinterHalo() { return undefined; },
	jawnosButtonBorderWidth() { return 2; },
	jawnosApptColour(s) { return s && s.colour; },
	jawnosTextureStroke() {}, jawnosTextureFillCircle() {}, jawnosPrinterText() {},
	jawnosTextureDark() { return false; }
};
vm.createContext(sandbox);
vm.runInContext(src, sandbox);
const appts = {
	__specs: { start: 0, timestamp: 1000, pseudonyms: [] },
	app1: { setting: { colour: '#123456' }, list: [
		{ type: 'start', formatted_name: 'A', timestamp: 500, duration: 100, s_percent: 0.5, s_start_percent: 0.4 }
	] }
};
const snap = () => ({ clears, resizes, headers, width: cw, height: ch });
sandbox.timelinePrinter(appts);
const s1 = snap();
sandbox.timelinePrinter(appts);
const s2 = snap();
cw = 0; // a released/lost backing store must repaint
const s2b = snap();
sandbox.timelinePrinter(appts);
const s3 = snap();
appts.app1.list[0].formatted_name = 'B';
sandbox.timelinePrinter(appts);
const s4 = snap();
ink = '#fff';
sandbox.timelinePrinter(appts);
const s5 = snap();
viewW = 900;
sandbox.timelinePrinter(appts);
const s6 = snap();
console.log(JSON.stringify({ s1, s2, s2b, s3, s4, s5, s6 }));
JS
	close $fh;
	my $out = `$node_bin $harness "$root/public/js/manager/timelineprinter.js" 2>&1`;
	my $run = eval { decode_json($out) };
	ok(ref $run eq 'HASH', 'the timeline repaint harness answered JSON') or diag($out);
	if (ref $run eq 'HASH') {
		my $s1 = $run->{'s1'};
		is($s1->{'clears'}, 1, 'the first paint clears once');
		is($s1->{'headers'}, 1, 'and draws the header');
		is($run->{'s2'}->{'clears'}, $s1->{'clears'}, 'the same data does not clear the timeline again');
		is($run->{'s2'}->{'headers'}, $s1->{'headers'}, 'nor redraw its header');
		is($run->{'s2'}->{'resizes'}, $s1->{'resizes'}, 'and assigns no canvas width or height');
		cmp_ok($run->{'s3'}->{'clears'}, '>', $run->{'s2'}->{'clears'}, 'a lost backing store repaints');
		cmp_ok($run->{'s3'}->{'headers'}, '>', $run->{'s2'}->{'headers'}, 'and draws its header again');
		is($run->{'s3'}->{'width'}, 1000, 'restoring the width it lost');
		cmp_ok($run->{'s4'}->{'clears'}, '>', $run->{'s3'}->{'clears'}, 'changed row data repaints');
		cmp_ok($run->{'s5'}->{'clears'}, '>', $run->{'s4'}->{'clears'}, 'a theme ink change repaints');
		cmp_ok($run->{'s6'}->{'clears'}, '>', $run->{'s5'}->{'clears'}, 'a resize repaints');
		cmp_ok($run->{'s6'}->{'resizes'}, '>', $run->{'s5'}->{'resizes'}, 'and assigns the new width');
		is($run->{'s6'}->{'width'}, 900, 'at the new box');
	}
}
else {
	diag('node is not installed; the timeline repaint harness is skipped');
}

# --- and the file parses ----------------------------------------------------
my $node = `command -v node 2>/dev/null`;
chomp $node if defined $node;
if ($node && -x $node) {
	my $out = `$node --check "$root/public/js/manager/timelineprinter.js" 2>&1`;
	my $status = $?;
	diag($out) if $status != 0;
	is($status, 0, 'node --check accepts the timeline printer');
}

done_testing();

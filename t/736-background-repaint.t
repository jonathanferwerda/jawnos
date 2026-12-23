# tests-for: public/js/chunks/backgroundprinter.js
# covers:    a same-picture poll leaves the backdrop canvas alone. The painter
#            used to assign canvas.width/height (which clears the backing store)
#            before its same-picture early return, so every appointment_viewer
#            poll blanked the wallpaper and returned without redrawing.
use strict;
use warnings;

use FindBin;
use lib "$FindBin::Bin/lib", "t/lib";
use Test::More;
use JSON::PP qw(decode_json);
use File::Temp qw(tempfile);
use File::Slurp qw(read_file);
use JawnOSTest;

my $repo = root();
my $node = `command -v node 2>/dev/null`;
chomp $node if defined $node;
plan skip_all => 'node is not installed' unless $node && -x $node;

my $harness = "$FindBin::Bin/736-background-repaint-harness.js";
my $out = `$node $harness $repo/public/js/chunks/backgroundprinter.js 2>&1`;
my $result = eval { decode_json($out) };
ok(ref $result eq 'HASH', 'the harness answered JSON')
	or diag($out);

is($result->{'c1'}, 1, 'the first picture clears the canvas once');
is($result->{'d1'}, 1, 'and draws it once');
is($result->{'c2'}, $result->{'c1'}, 'the same picture again does not clear the canvas');
is($result->{'d2'}, $result->{'d1'}, 'and does not redraw it');
cmp_ok($result->{'c3'}, '>', $result->{'c2'}, 'a different picture clears again');
cmp_ok($result->{'d3'}, '>', $result->{'d2'}, 'and redraws');
is($result->{'held_src'}, '/held.jpg', 'a held pick wins over an old in-flight answer');
is($result->{'held_value'}, 'landscape:held',
	'and is written into the payload a timeline pan repaints from');
is_deeply($result->{'backing'}, { width => 800, height => 600 },
	'a picture is drawn at device-pixel resolution (2x the CSS box)');
is($result->{'css_height'}, '300px',
	'and the CSS box stays at the viewport height');
cmp_ok($result->{'cleared_redraws'}, '>', 0,
	'a same picture whose backing store was lost is redrawn, not left blank');
is($result->{'refreshed'}, 1, 'backgroundPrinterRefresh reports the repaint');
cmp_ok($result->{'refresh_redraws'}, '>', 0, 'and the forced repaint draws the picture again');
is($result->{'refreshed_after_poll'}, 1, 'a forced repaint after a wallpaper-less poll still reports');
cmp_ok($result->{'refresh_after_poll_redraws'}, '>', 0,
	'a wallpaper-less poll during the wait does not strand the picture: the repaint draws it again');
is($result->{'last_src'}, '/held.jpg', 'and it repaints the last picture, not the empty poll payload');
is($result->{'toggle_after_refresh'}, 'on', 'and the background_images toggle is restored so polls stop hiding the canvas');
ok($result->{'moved_top'}, 'the backdrop canvas is moved to the top level, out of any container that can hide it');
cmp_ok($result->{'watchdog_redraws'}, '>', 0,
	'a lost backing store is repainted by the watchdog without waiting for a poll or a reload');
cmp_ok($result->{'pixel_watchdog_redraws'}, '>', 0,
	'blank pixels at full size are sampled and repainted by the watchdog');
is($result->{'hidden_watchdog_redraws'}, 0,
	'a hidden page skips the watchdog pixel readback');
cmp_ok($result->{'shown_watchdog_redraws'}, '>', 0,
	'showing it lets the watchdog repaint a lost store again');
is($result->{'tone'}, 'dark', 'a pick that names its tone publishes it for the printers');
is($result->{'window_tone'}, 'dark', 'and on the window global canvas text reads');
my $bgjs = read_file("$repo/public/js/chunks/backgroundprinter.js");
like($bgjs, qr/function backgroundHostOwns\(/, 'the backdrop knows when the compositor owns it');
like($bgjs, qr/window\.JawnDesktop\.hostBackdrop/, 'from the host-backdrop bridge marker');
like($bgjs, qr/backgroundHostTone\(source\)/, 'the host backdrop still publishes its tone/ink');
like($bgjs, qr/currentBackground = 'host'/, 'and leaves the page canvas empty');
like($bgjs, qr/if \(backgroundHostOwns\(\)\) \{ return; \}/,
	'the watchdog is off while the host owns the backdrop');

# --- plain and fallback repaints are skipped too ----------------------------
# A plain backdrop holds no pixels: the backing store is released once, not
# cleared on every poll, and a picture restores it. The no-picture fallback
# (header clock + rail) is keyed on its moment, clothes, theme and box; an
# unchanged poll does not run it again, while a changed moment or a lost store
# does.
my ($fh, $harness2) = tempfile(SUFFIX => '.js', UNLINK => 1);
print $fh <<'JS';
const fs = require('fs'), vm = require('vm');
const src = fs.readFileSync(process.argv[2], 'utf8');
let clears = 0, draws = 0, resizes = 0, headers = 0, clothes = 0;
let cw = 0, ch = 0;
const canvas = { style: {} };
Object.defineProperty(canvas, 'width', { get() { return cw; }, set(v) { cw = v; resizes++; } });
Object.defineProperty(canvas, 'height', { get() { return ch; }, set(v) { ch = v; resizes++; } });
const ctx = {
	save() {}, restore() {},
	clearRect() { clears++; },
	drawImage() { draws++; },
	getImageData() { return { data: [10, 20, 30, 255] }; }
};
canvas.getContext = function () { return ctx; };
const body = { insertBefore() {}, appendChild() {} };
canvas.parentNode = body;
const windowRef = { devicePixelRatio: 1 };
function jq(sel) {
	if (sel === windowRef) { return { height: () => 300 }; }
	return { show() {}, width: () => 400, height: () => 300, css() {} };
}
const document = {
	body,
	getElementById(id) { return id === 'background' ? canvas : null; }
};
const localStorage = { getItem() { return ''; }, setItem() {} };
function ImageFake() {
	this.naturalWidth = 400; this.naturalHeight = 300;
	const self = this;
	Object.defineProperty(this, 'src', { set(value) {
		self._src = value;
		if (self.onload) { self.onload(); }
	} });
}
const sandbox = {
	window: windowRef, document, $: jq, localStorage, Image: ImageFake,
	headerPrinter() { headers++; },
	clotheslineHanger() { clothes++; },
	headerHeight: 0, clothesLineHeight: 0, clotheslineEnabled: true,
	jawnosPrinterInk() { return '#000'; },
	jawnosPrinterLine() { return '#456'; },
	jawnosPrinterHalo() { return undefined; },
	setInterval() { return 7; }, clearInterval() {},
	console, Math, Date, isFinite, Number, String, Object, Array
};
vm.createContext(sandbox);
vm.runInContext(src, sandbox);
const snap = () => ({ clears, draws, resizes, headers, clothes, width: cw, height: ch });
sandbox.backgroundPrinter({ __specs: { wallpaper: { kind: 'plain' } } }, {});
const p1 = snap();
sandbox.backgroundPrinter({ __specs: { wallpaper: { kind: 'plain' } } }, {});
const p2 = snap();
sandbox.backgroundPrinter({ __specs: { wallpaper: { kind: 'landscape', url: '/a.jpg', opacity: 1, tone: 'dark' } } }, {});
const pic = snap();
const fb_payload = { __specs: { timestamp: 100 } };
const fb_response = { clothesline: [{ app: 'a', formatted_name: 'A' }] };
sandbox.backgroundPrinter(fb_payload, fb_response);
const f1 = snap();
sandbox.backgroundPrinter(fb_payload, fb_response);
const f2 = snap();
sandbox.backgroundPrinter({ __specs: { timestamp: 101 } }, fb_response);
const f3 = snap();
sandbox.backgroundPrinter({ __specs: { timestamp: 101 } }, { clothesline: [{ app: 'a', formatted_name: 'B' }] });
const f4 = snap();
cw = 0;
sandbox.backgroundPrinter({ __specs: { timestamp: 101 } }, { clothesline: [{ app: 'a', formatted_name: 'B' }] });
const f5 = snap();
console.log(JSON.stringify({ p1, p2, pic, f1, f2, f3, f4, f5 }));
JS
close $fh;
my $out2 = `$node $harness2 $repo/public/js/chunks/backgroundprinter.js 2>&1`;
my $r2 = eval { decode_json($out2) };
ok(ref $r2 eq 'HASH', 'the plain/fallback harness answered JSON') or diag($out2);
if (ref $r2 eq 'HASH') {
	is($r2->{'p1'}->{'width'}, 0, 'a plain backdrop releases its backing store');
	is($r2->{'p1'}->{'clears'}, 0, 'without clearing a canvas that holds no pixels');
	is($r2->{'p2'}->{'resizes'}, $r2->{'p1'}->{'resizes'}, 'and a repeated plain poll touches nothing');
	is($r2->{'pic'}->{'width'}, 400, 'a picture restores the backing store at its box');
	is($r2->{'pic'}->{'height'}, 300, 'and its height');
	is($r2->{'pic'}->{'draws'}, 1, 'and draws once');
	is($r2->{'f1'}->{'headers'}, 1, 'the fallback paints the header once');
	is($r2->{'f1'}->{'clothes'}, 1, 'and hangs the rail');
	is($r2->{'f2'}->{'headers'}, $r2->{'f1'}->{'headers'}, 'an unchanged fallback poll paints no header again');
	is($r2->{'f2'}->{'clothes'}, $r2->{'f1'}->{'clothes'}, 'and re-hangs no rail');
	cmp_ok($r2->{'f3'}->{'headers'}, '>', $r2->{'f2'}->{'headers'}, 'a changed moment repaints the fallback');
	cmp_ok($r2->{'f4'}->{'clothes'}, '>', $r2->{'f3'}->{'clothes'}, 'a changed rail repaints it');
	cmp_ok($r2->{'f5'}->{'headers'}, '>', $r2->{'f4'}->{'headers'}, 'a lost backing store repaints it');
	is($r2->{'f5'}->{'width'}, 400, 'and restores the box');
}

done_testing();

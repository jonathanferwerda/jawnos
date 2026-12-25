# tests-for: public/js/manager/manager/07_timeshift.js public/js/manager/clothesline/01_timeline.js public/js/chunks/printer_common.js
# covers:    returning to the present (the now button or a double-tap on the
#            backdrop) slides the drawn view home instead of cutting to it, in
#            at most one second, and still lands on the present when there is no
#            view to animate; the double-tap and the Now button share the reset.

use strict;
use warnings;

use FindBin;
use lib "$FindBin::Bin/lib", "t/lib";
use Test::More;
use File::Slurp qw(read_file);
use File::Temp qw(tempfile);
use RepoSource;

my $root      = repo_root();
my $timeshift = read_file("$root/public/js/manager/manager/07_timeshift.js");
my $timeline  = read_file("$root/public/js/manager/clothesline/01_timeline.js");
my $common    = read_file("$root/public/js/chunks/printer_common.js");

# --- the double-tap still goes through the one reset -------------------------
like($common, qr/function printerBackgroundDblClick\(\) \{[\s\S]*?nowResetter\(\);/,
	'the backdrop double-tap still calls nowResetter');

# --- nowResetter slides, then lands ------------------------------------------
like($timeshift, qr/function nowResetter\(\) \{/,
	'nowResetter remains the single way back to the present');
like($timeshift, qr/typeof timelineSlideToNow == 'function' && timelineSlideToNow\(nowResetterArrived\)/,
	'it hands the move to the slide, with the landing as its finish step');
like($timeshift, qr/function nowResetterArrived\(\) \{[\s\S]*?calculator\(\);/,
	'and lands by fetching the present when there is nothing to animate');
like($timeshift, qr/function nowResetter\(\) \{[\s\S]{0,1400}localStorage\.setItem\('time_machine',''\);/,
	'the time machine anchor is released before the slide starts');

# --- the slide is bounded at one second and leaves the anchor alone ----------
like($timeline, qr/var JAWNOS_NOW_SLIDE_MAX_MS = 1000;/,
	'the slide may take at most one second');
like($timeline, qr/function timelineSlideToNow\(finish\) \{/,
	'the slide is its own function');
like($timeline, qr/Math\.min\(JAWNOS_NOW_SLIDE_MAX_MS, Math\.max\(200, Math\.abs\(total\) \/ span \* 500\)\)/,
	'its duration is scaled by distance and clamped to the maximum');
like($timeline, qr/timelineScroller\(\{ sdiff: have - want, source: 'slide' \}\)/,
	'each frame moves the view exactly, without re-anchoring the time machine');
like($timeline, qr/if \(p >= 1\) \{[\s\S]{0,180}finish\(\)/,
	'the landing runs on the tick the one-second bound is reached');
like($timeline, qr/if \(Math\.abs\(total\) <= Math\.max\(50, span \/ ww\)\) \{ return false; \}/,
	'a view already at the present is not animated');

# --- a runtime harness: the slide lands on now inside the second ------------
my $node_bin = `command -v node 2>/dev/null`;
chomp $node_bin if defined $node_bin;
SKIP: {
	skip 'node not available for the slide runtime check', 6 unless $node_bin && -x $node_bin;
	for my $case (
		{ name => 'a minute away',     away => 60000,      within => 300 },
		{ name => 'ten hours away',    away => 36000000,   within => 1100 },
	) {
		my $away   = $case->{away};
		my $within = $case->{within};
		my $js = <<'JS';
const fs = require('fs'), vm = require('vm');
const src = fs.readFileSync(process.argv[2], 'utf8');
const a = src.indexOf('var JAWNOS_NOW_SLIDE_MAX_MS');
const b = src.indexOf('// A trackpad swipe arrives');
if (a < 0 || b < 0) { console.error('slide source not found'); process.exit(1); }
let now = 1000000000;
Date.now = () => now;
const target = now;
const specs = { timestamp: target - __AWAY__, start: target - __AWAY__ - 900000, end: target - __AWAY__ + 900000 };
const response = { appts: { __specs: specs } };
const clothesLinePos = {};
const frames = [];
let rafCalls = 0;
function requestAnimationFrame(fn) { rafCalls++; frames.push(fn); return rafCalls; }
function cancelAnimationFrame() {}
function numeral(v) { return { value: () => v }; }
function $(sel) { return { width: () => 1200 }; }
const calls = [];
function timelineScroller(data) {
	if (data.source !== 'slide') { throw new Error('unexpected source ' + data.source); }
	calls.push(data);
	specs.timestamp -= data.sdiff;
	specs.start -= data.sdiff;
	specs.end -= data.sdiff;
}
function graphicalize() {}
const sandbox = { response, clothesLinePos, requestAnimationFrame, cancelAnimationFrame, numeral, $, timelineScroller, graphicalize, Math, Date, isFinite, Object, Number, Array };
vm.createContext(sandbox);
vm.runInContext(src.slice(a, b), sandbox);
let finished = 0;
const started = sandbox.timelineSlideToNow(() => { finished++; });
if (started !== true) { console.error('slide did not start'); process.exit(1); }
let elapsed = 0;
while (frames.length && elapsed < 3000) {
	const fn = frames.shift();
	fn(elapsed);
	elapsed += 16;
}
const error = [];
if (finished !== 1) error.push('finish called ' + finished + ' times');
if (Math.abs(specs.timestamp - target) > 2) error.push('landed at ' + specs.timestamp + ' not ' + target);
if (elapsed > __WITHIN__) error.push('took ' + elapsed + 'ms');
if (calls.length < 2) error.push('did not animate (' + calls.length + ' frames)');
if (error.length) { console.error(error.join('; ')); process.exit(1); }
JS
		$js =~ s/__AWAY__/$away/g;
		$js =~ s/__WITHIN__/$within/g;
		my ($fh, $harness) = tempfile(SUFFIX => '.js', UNLINK => 1);
		print $fh $js;
		close $fh;
		my $out = `$node_bin $harness $root/public/js/manager/clothesline/01_timeline.js 2>&1`;
		is($? >> 8, 0, "slides home from $case->{name} within the bound")
			or diag($out);
	}
}

done_testing();

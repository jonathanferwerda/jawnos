# tests-for: public/js/manager/windows/03_stack.js public/css/manager.css
# covers:    A window that is front of the stack but fully covered by a panel,
#            another window or the desk background pauses its app content and
#            its media, dispatches jawnos:window-visibility, and restores it
#            when the window is exposed or brought forward. A window that is
#            only partly covered, or only half on the screen, keeps drawing;
#            the check samples the whole window frame, so a window in a
#            cascade (content covered, title bar showing) keeps drawing and a
#            paused window is woken instead of staying blank behind a partly
#            covering window.

use strict;
use warnings;
use utf8;

use FindBin;
use lib "$FindBin::Bin/lib", "t/lib", "$FindBin::Bin/../lib";
use Test::More;
use JawnOSTest;
use File::Slurp qw(read_file);
use File::Temp qw(tempfile);

my $root = "$FindBin::Bin/..";
my $js = read_file("$root/public/js/manager/windows/03_stack.js");
my $css = read_file("$root/public/css/manager.css");

like($js, qr/function jawnosWindowActuallyVisible\(/, 'a window is checked against the glass, not just the z stack');
like($js, qr/document\.elementFromPoint\(/, 'the check samples what is actually on top');
like($js, qr/rect\.top \+ 1/, 'the edge walk hugs the window frame, so a thin strip in a cascade is found');
like($js, qr/function jawnosWindowVisibleBox\(/, 'the check judges the part of the window that is on the screen');
like($js, qr/function jawnosWindowVisibleBox\(win\) \{\s*var rect = \(win && win\.getBoundingClientRect\)/, 'the check samples the window frame, which stays hit-testable while its content is paused');
like($js, qr/function jawnosWindowVisualSet\(/, 'the content has an explicit pause and resume');
like($js, qr/jawnos_visual_paused/, 'the paused state is a class the CSS can see');
like($js, qr/jawnos:window-visibility/, 'the app is told when its window is hidden and shown');
like($js, qr/function jawnosWindowVisualWake\(/, 'bringing a window forward restores it before the next paint');
like($js, qr/jawnosWindowVisualWake\(target\)/, 'the window stacker wakes the target it raises');
like($js, qr/setInterval\(jawnosWindowVisibilitySweep, 1000\)/, 'a slow sweep catches a cover that does not move the stack');
like($js, qr/setTimeout\(jawnosWindowVisibilitySweep, 700\)/, 'the wake sweep waits for the raise travel to land');
like($js, qr/if \(document\.querySelector\('\.wind\.jawnos_effect_travel'\)\) \{ return; \}/,
	'a visible sweep waits for a traveling window to land');
like($js, qr/visibilitychange/, 'a hidden page pauses every window');
like($js, qr/\.pause\(\)/, 'a playing video or audio clip is paused with the content');

like($css, qr/\.wind\.jawnos_visual_paused > \.window_contents\s*\{[^}]*content-visibility:\s*hidden/s,
	'the covered content stops rendering, while its frame stays');
like($css, qr/\.wind\.jawnos_visual_paused > \.window_contents[^{]*\{[^}]*animation-play-state:\s*paused/s,
	'and its CSS animations stop');

# --- idle infinite animations stay on the compositor ------------------------
# The astray clock's breathing halo and the waiting-mail pulse were box-shadow
# keyframes, repainting their element every frame. They now animate only opacity
# and transform (the clock's glow is a pseudo-element); the sync turn stays
# compositor-only.
my ($clock_keyframes) = $css =~ /(\@keyframes taskbar_clock_astray\s*\{.*?\n\})/s;
ok($clock_keyframes, 'the astray clock keyframes are present');
like($clock_keyframes // '', qr/opacity:/, 'the astray clock breathes with opacity');
like($clock_keyframes // '', qr/transform:/, 'and transform');
unlike($clock_keyframes // '', qr/box-shadow|border-color|background-color/, 'and repaints no shadow or colour');
like($css, qr/#taskbar_clock\[astray="yes"\]::after\s*\{[^}]*animation:\s*taskbar_clock_astray/s,
	'the glow itself rides the animated pseudo-element');
like($css, qr/#taskbar_clock\[astray="yes"\]\s*\{[^}]*box-shadow:[^;]*rgba\(255, 205, 40, 0\.8\)/s,
	'with a static warm halo on the plate');
my ($mail_keyframes) = $css =~ /(\@keyframes mail_dot_pulse\s*\{.*?\n\})/s;
ok($mail_keyframes, 'the waiting-mail keyframes are present');
like($mail_keyframes // '', qr/opacity:/, 'the mail pulse breathes with opacity');
like($mail_keyframes // '', qr/transform:/, 'and transform');
unlike($mail_keyframes // '', qr/box-shadow/, 'and repaints no shadow');
like($css, qr/\@keyframes folders_sync_turn \{ to \{ transform: rotate\(360deg\); \} \}/,
	'the sync turn stays a composited rotation');
like($css, qr/prefers-reduced-motion: reduce\) \{\s*#start_menu img\[waiting="yes"\][\s\S]{0,200}animation: none/s,
	'reduced motion stops the mail pulse');

my $node = (grep { -x $_ } map { "$_/node" } split /:/, ($ENV{PATH} || ''))[0];
SKIP: {
	skip 'node is needed to play the visibility check', 4 unless $node;

	my ($fh, $harness) = tempfile(SUFFIX => '.js', UNLINK => 1);
	print $fh <<'JS';
const fs = require('fs');
const src = fs.readFileSync(process.argv[2], 'utf8');
function grab(name) {
	const re = new RegExp('function ' + name + '\\([^)]*\\) \\{[\\s\\S]*?\\n\\}');
	const m = src.match(re);
	if (!m) { throw new Error('missing ' + name); }
	return m[0];
}
let bad = 0;
function check(ok, name) { if (!ok) { bad++; console.log('FAIL ' + name); } }
try {
	var fakeWin = {
		getBoundingClientRect: function () { return { left: 0, top: 0, right: 100, bottom: 100, width: 100, height: 100 }; },
		querySelector: function () { return null; },
		contains: function () { return false; }
	};
	var document = {
		hidden: false,
		documentElement: { clientWidth: 100, clientHeight: 100 },
		elementFromPoint: function () { return fakeWin; }
	};
	var window = { innerWidth: 100, innerHeight: 100 };
	var $ = function () {
		return {
			length: 1,
			is: function () { return true; },
			hasClass: function () { return false; },
			attr: function () { return 'yes'; }
		};
	};
	eval(grab('jawnosWindowContentBox'));
	eval(grab('jawnosWindowVisibleBox'));
	eval(grab('jawnosWindowActuallyVisible'));
	check(jawnosWindowActuallyVisible(fakeWin) === true, 'the window itself on top is visible');
var centerCalls = 0;
document.elementFromPoint = function () { centerCalls++; return fakeWin; };
check(jawnosWindowActuallyVisible(fakeWin) === true && centerCalls === 1, 'a plainly visible window answers from its centre sample');
document.elementFromPoint = function () { return fakeWin; };
	document.elementFromPoint = function (x, y) { return (y >= 50) ? fakeWin : {}; };
	check(jawnosWindowActuallyVisible(fakeWin) === true, 'a partly covered window keeps drawing through its exposed half');
	document.elementFromPoint = function () { return {}; };
	check(jawnosWindowActuallyVisible(fakeWin) === false, 'a cover over every sample point pauses it');
	document.elementFromPoint = function () { return fakeWin; };
	document.hidden = true;
	check(jawnosWindowActuallyVisible(fakeWin) === false, 'a hidden page pauses it');
	document.hidden = false;
	fakeWin.getBoundingClientRect = function () { return { left: 0, top: 0, right: 0, bottom: 0, width: 0, height: 0 }; };
	check(jawnosWindowActuallyVisible(fakeWin) === false, 'an off-screen window is not visible');
	fakeWin.getBoundingClientRect = function () { return { left: 0, top: 90, right: 100, bottom: 240, width: 100, height: 150 }; };
	document.elementFromPoint = function (x, y) { return (y <= 99) ? fakeWin : {}; };
	check(jawnosWindowActuallyVisible(fakeWin) === true, 'a window half off the bottom of the screen still draws its visible half');
	fakeWin.getBoundingClientRect = function () { return { left: 0, top: 0, right: 100, bottom: 100, width: 100, height: 100 }; };
	document.elementFromPoint = function (x, y) { return (y < 20) ? fakeWin : {}; };
	check(jawnosWindowActuallyVisible(fakeWin) === true, 'a paused window whose frame shows through an exposed edge is woken, not left blank');
	fakeWin.querySelector = function () { return { getBoundingClientRect: function () { return { left: 0, top: 20, right: 100, bottom: 100, width: 100, height: 80 }; } }; };
	document.elementFromPoint = function (x, y) { return (y < 2) ? fakeWin : {}; };
	check(jawnosWindowActuallyVisible(fakeWin) === true, 'stacking is a cascade: content fully covered but a two-pixel strip of title bar showing keeps it drawing');
	document.elementFromPoint = function () { return {}; };
	check(jawnosWindowActuallyVisible(fakeWin) === false, 'a cover over every point, frame included, still pauses it');
}
catch (e) { bad++; console.log('FAIL ' + e.message); }
console.log(bad ? 'bad' : 'ok');
process.exit(bad ? 1 : 0);
JS
	close $fh;
	my $out = `$node $harness $root/public/js/manager/windows/03_stack.js 2>&1`;
	is($? >> 8, 0, 'the visibility check follows the top element and the page state');
}

like($js, qr/document\.querySelector\('\.wind\.jawnos_effect_travel'\)/, 'the sweep checks travel state natively');
like($js, qr/var centerHit = document\.elementFromPoint\(\(rect\.left \+ rect\.right\) \/ 2, \(rect\.top \+ rect\.bottom\) \/ 2\)/, 'a plainly visible window is answered from one centre sample before the edge walk');
like($js, qr/!document\.querySelector\('\.wind'\)\) \{ return; \}/, 'and skips the jQuery each on an empty desk');
like($js, qr/document\.querySelectorAll\('\.wind\[view="left"\], \.wind\[view="right"\]'\)/, 'the background adjuster reads edge windows natively');

# --- the move recorder does not scan every node on every event -------------
# The wheel/touch/click/key/change .wind handler used to ask jQuery for the
# computed overflow of every div and span on every event; on the Claims board
# that pegged a core while scrolling or typing. The scrollable elements are
# cached on the window and refreshed on a DOM mutation.
like($js, qr/var jawnosWindowScrollableNodes = function\(wind\)/, 'the window keeps a scrollable-element cache helper');
like($js, qr/var scrollNodes = jawnosWindowScrollableNodes\(wind\);/, 'the move recorder reads the cached scrollable nodes');
unlike($js, qr/wind\.find\('div,span'\)\.each/, 'the move recorder no longer scans every div and span per event');
unlike($js, qr/if \(ac\.is\(':visible'\)\)/, 'the dead :visible check is gone from the move recorder');
like($js, qr/entry\.observer\.observe\(el, \{ childList: true, subtree: true \}\)/, 'a window DOM change marks the scrollable cache stale');
like($js, qr/now - entry\.at < 500/, 'a churning window rescans at most twice a second');

SKIP: {
	skip 'node is needed to play the scrollable-node cache', 6 unless $node;
	my ($fh, $harness) = tempfile(SUFFIX => '.js', UNLINK => 1);
	print $fh <<'JS';
const fs = require('fs');
const src = fs.readFileSync(process.argv[2], 'utf8');
const m = src.match(/var jawnosWindowScrollableNodes = function\(wind\) \{[\s\S]*?\n\};/);
if (!m) { console.log('FAIL missing helper'); process.exit(1); }
let bad = 0;
function check(ok, name) { if (!ok) { bad++; console.log('FAIL ' + name); } }
let scans = 0, styles = 0, now = 1000, observerCb = null;
Date.now = function () { return now; };
class FakeMO { constructor(cb) { observerCb = cb; } observe() {} }
global.MutationObserver = FakeMO;
global.window = { getComputedStyle: function (v) { styles++; return { overflow: v.overflow }; } };
const scrollNode = { overflow: 'scroll' };
const plainNode = { overflow: 'auto' };
const el = {
	querySelectorAll: function (sel) { scans++; check(sel === 'div,span', 'queries div and span'); return [scrollNode, plainNode]; }
};
eval(m[0]);
const first = jawnosWindowScrollableNodes([el]);
check(scans === 1, 'first call scans once');
check(first.length === 1 && first[0] === scrollNode, 'keeps only overflow:scroll nodes');
const before = styles;
const second = jawnosWindowScrollableNodes([el]);
check(scans === 1 && styles === before, 'a repeated event reuses the cached list');
check(second.length === 1, 'the cached list holds the scroll node');
observerCb();
now += 600;
jawnosWindowScrollableNodes([el]);
check(scans === 2, 'a window DOM mutation rescans after the floor');
observerCb();
now += 100;
jawnosWindowScrollableNodes([el]);
check(scans === 2, 'a mutation inside the floor keeps the last list');
console.log(bad ? 'bad' : 'ok');
process.exit(bad ? 1 : 0);
JS
	close $fh;
	my $out = `$node $harness $root/public/js/manager/windows/03_stack.js 2>&1`;
	is($? >> 8, 0, 'the scrollable-element cache scans once per change, not once per event');
}

done_testing();

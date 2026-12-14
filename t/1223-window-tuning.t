# tests-for: public/css/manager.css public/js/manager/windows.js public/js/manager/windows/00_store.js public/js/manager/windows/02_fit.js public/js/manager/windows/03_stack.js public/js/manager/windows/06_emerge.js public/js/manager/windows/07_prefetch.js
# covers:    Stage 5 of docs/refresh-roadmap.md. The window manager's geometry,
#            offsets, thresholds and z-index bands are read from the stylesheet,
#            not literals in a tuning branch, so a tuning change is a CSS edit
#            applied in place. The stored-shell drag rebuild and the pile snap
#            are data decisions (a marker on the stored clone, a CSS mode), not
#            new shell branches. The defaults are the values the code shipped.

use strict;
use warnings;

use FindBin;
use lib "$FindBin::Bin/lib", "t/lib";
use Test::More;
use File::Slurp qw(read_file);
use File::Temp qw(tempfile);
use RepoSource qw(repo_root js_source);

my $root     = repo_root();
my $css      = read_file("$root/public/css/manager.css");
my $windows  = js_source('public/js/manager/windows.js');
my $store    = js_source('public/js/manager/windows/00_store.js');
my $fit      = js_source('public/js/manager/windows/02_fit.js');
my $stack    = js_source('public/js/manager/windows/03_stack.js');
my $emerge   = js_source('public/js/manager/windows/06_emerge.js');
my $prefetch = js_source('public/js/manager/windows/07_prefetch.js');

# --- the stylesheet is where a tuning value lives ---------------------------
# Each default is the number the shell shipped before the value had a name.
like($css, qr/--window_half_edge:\s*32px/, 'the half-snap distance is a CSS value');
like($css, qr/--window_snap_top_gap:\s*10px/, 'the top-line snap reach is a CSS value');
like($css, qr/--window_snap_min_delta:\s*0\.5px/, 'the snap-motion threshold is a CSS value');
like($css, qr/--window_drag_move_min:\s*4px/, 'the drag-move threshold is a CSS value');
like($css, qr/--window_drag_click_ms:\s*250ms/, 'the click window is a CSS value');
like($css, qr/--window_prefetch_wait_ms:\s*350ms/, 'the prefetch wait is a CSS value');
like($css, qr/--window_prefetch_retry_ms:\s*600000ms/, 'the prefetch retry is a CSS value');
like($css, qr/--window_emerge_header_gap:\s*2px/, 'the header offset is a CSS value');
like($css, qr/--window_pile_snap:\s*block/, 'the pile-snap mode is a CSS value');
like($css, qr/--window_top_level_base:\s*100/, 'the ordinary z band is a CSS value');
like($css, qr/--window_always_on_top_base:\s*200000/, 'the on-top z band is a CSS value');
like($css, qr/--window_frame_z_floor:\s*2147483000/, 'the frame-ring z floor is a CSS value');

# --- one reader, with the old numbers as fallbacks ---------------------------
like($windows, qr/function jawnosWindowTune\(name, fallback\)/,
	'a number tuning value is read through one helper');
like($windows, qr/getComputedStyle\(root\)\.getPropertyValue\(name\)/,
	'from the computed CSS custom property');
like($windows, qr/return isFinite\(value\) \? value : fallback;/,
	'a page without the variable keeps the fallback');
like($windows, qr/function jawnosWindowTuneText\(name, fallback\)/,
	'a word-valued dial reads through one helper');
like($windows, qr/var top_level_now = jawnosWindowTune\('--window_top_level_base', 100\);/,
	'the ordinary z band is read at boot, default 100');

# --- the fit's values are the CSS value, not a literal ----------------------
like($fit, qr/var edge = jawnosWindowFitTune\('--window_half_edge', JAWNOS_HALF_EDGE\);/,
	'the half band reads --window_half_edge');
unlike($fit, qr/if \(x <= JAWNOS_HALF_EDGE\) \{ return 'left'; \}/,
	'the band no longer compares against the raw default');
like($fit, qr/windowTopLimit\(\) \+ jawnosWindowFitTune\('--window_snap_top_gap', 10\)/,
	'the drop near the top reads --window_snap_top_gap');
like($fit, qr/Math\.abs\(was - ok\) > jawnosWindowFitTune\('--window_snap_min_delta', 0\.5\)/,
	'the snap motion reads --window_snap_min_delta');
like($fit, qr/jawnosWindowFitTune\('--window_drag_move_min', 4\)/,
	'the move threshold reads --window_drag_move_min');
like($fit, qr/jawnosWindowFitTune\('--window_drag_click_ms', 250\)/,
	'the click window reads --window_drag_click_ms');

# --- the pile snap is a data decision ---------------------------------------
like($fit, qr/jawnosWindowFitTuneText\('--window_pile_snap', 'block'\) === 'single'/,
	'the pile-snap mode is read from CSS, default block');
like($fit, qr/windowTiledBlockEls\(win, dragGroup\)/,
	'the block landing is still the default');
like($fit, qr/\$\.each\(block, function\(i, el\) \{ jawnosWindowEffect\(\$\(el\), 'snap'\); \}\);/,
	'every card in the chosen set receives the snap');

# --- the stored-shell drag rebuild is a data decision -----------------------
like($store, qr/node\.setAttribute\('data-stored-shell', '1'\)/,
	'a captured shell is marked as a clone');
like($store, qr/function jawnosWindowsShellMark\(html\)/,
	'and an older shell is marked when it is painted');
like($store, qr/jawnosWindowsShellMark\(jawnosWindowsRestamp\(row\.shell, row\.ts, timestamp\)\)/,
	'the restore paints the marked shell');
like($fit, qr/function jawnosWindowStoredShell\(win\)/,
	'the drag repair asks about the stored-shell data');
like($fit, qr/getAttribute\('data-stored-shell'\) === '1'/,
	'which is the marker, not the leftover widget class');
like($fit, qr/if \(jawnosWindowStoredShell\(win\)\) \{\s*try \{ win\.draggable\('destroy'\); \}/,
	'a marked clone is rebuilt');
unlike($fit, qr/if \(win\.hasClass\('ui-draggable'\)\) \{\s*try \{ win\.draggable\('destroy'\)/,
	'the class alone no longer decides the rebuild');

# --- the prefetch timing and header offset are CSS --------------------------
like($prefetch, qr/function jawnosWindowsPrefetchWait\(\)/,
	'the prefetch wait is read at call time');
like($prefetch, qr/jawnosWindowTune\('--window_prefetch_wait_ms', JAWNOS_WINDOWS_PREFETCH_WAIT\)/,
	'from --window_prefetch_wait_ms');
like($prefetch, qr/jawnosWindowTune\('--window_prefetch_retry_ms', JAWNOS_WINDOWS_PREFETCH_RETRY\)/,
	'and the retry from --window_prefetch_retry_ms');
unlike($prefetch, qr/Date\.now\(\) - tried < JAWNOS_WINDOWS_PREFETCH_RETRY/,
	'the retry branch no longer compares the literal default');
unlike($prefetch, qr/\}, JAWNOS_WINDOWS_PREFETCH_WAIT\);/,
	'and the idle timer no longer schedules the literal default');
like($emerge, qr/jawnosWindowEmergeCssNumber\('--window_emerge_header_gap', 2\)/,
	'the prefetched header offset reads --window_emerge_header_gap');
unlike($emerge, qr/'calc\(var\(--navbar_h, 36px\) - 2px\)'/,
	'the header fit no longer writes the literal offset');

# --- the z-index bands are CSS ----------------------------------------------
like($stack, qr/var jawnos_always_on_top_base = jawnosWindowStackTune\('--window_always_on_top_base', 200000\);/,
	'the on-top band is read from CSS at boot');
like($stack, qr/Math\.max\(jawnosWindowStackTune\('--window_frame_z_floor', 2147483000\), z \+ 3\)/,
	'and the frame-ring floor follows --window_frame_z_floor');

# --- the runtime: a CSS change really moves the geometry --------------------
my $node = `command -v node 2>/dev/null`;
chomp $node if defined $node;
SKIP: {
	skip 'node is needed to play the tuned geometry', 1 unless $node && -x $node;

	my ($fh, $harness) = tempfile(SUFFIX => '.js', UNLINK => 1);
	print $fh <<'JS';
'use strict';
const fs = require('fs');
const vm = require('vm');

let css = {};
const windowStub = { width: 1000, height: 800 };

function chain() {
	return {
		length: 0,
		on: function () { return this; },
		closest: function () { return { length: 0 }; },
		offset: function () { return { top: 0 }; },
		width: function () { return 0; },
		height: function () { return 0; },
		find: function () { return this; },
		each: function () { return this; },
		css: function () { return this; },
		attr: function () { return undefined; }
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
	if (sel && typeof sel === 'object') {
		const one = chain();
		one.length = 1;
		one[0] = sel;
		return one;
	}
	return chain();
}

const sandbox = {
	window: windowStub,
	document: { documentElement: {} },
	navigator: { userAgent: 'test' },
	$: $,
	jQuery: $,
	Math: Math,
	JSON: JSON,
	Date: Date,
	parseFloat: parseFloat,
	isFinite: isFinite,
	console: console,
	setTimeout: function () { return 0; },
	clearTimeout: function () {},
	setInterval: function () { return 0; },
	clearInterval: function () {},
	getComputedStyle: function () {
		return { getPropertyValue: function (name) { return css[name] || ''; } };
	}
};
vm.createContext(sandbox);
for (const f of process.argv.slice(2)) {
	vm.runInContext(fs.readFileSync(f, 'utf8'), sandbox);
}

let failures = 0;
function eq(name, got, want) {
	if (got !== want) { failures++; console.log('not ok - ' + name + ': ' + got + ' != ' + want); }
	else { console.log('ok - ' + name); }
}

// The default path: no variable, the shipped 32px band.
eq('the default band begins at the edge', sandbox.windowHalfEdgeAt(20), 'left');
eq('the default band is a short reach', sandbox.windowHalfEdgeAt(80), '');

// A CSS edit alone widens the drop zone: 80 is now inside the band.
css['--window_half_edge'] = '100px';
eq('a wider CSS band moves the geometry', sandbox.windowHalfEdgeAt(80), 'left');
eq('and the band ends where CSS says', sandbox.windowHalfEdgeAt(120), '');

// The prefetch timing is the CSS value too.
css['--window_prefetch_wait_ms'] = '900ms';
css['--window_prefetch_retry_ms'] = '1200ms';
eq('the prefetch wait follows CSS', sandbox.jawnosWindowsPrefetchWait(), 900);
eq('the prefetch retry follows CSS', sandbox.jawnosWindowsPrefetchRetry(), 1200);
css['--window_prefetch_wait_ms'] = '';
css['--window_prefetch_retry_ms'] = '';
eq('with no variable the wait is the old 350', sandbox.jawnosWindowsPrefetchWait(), 350);
eq('and the retry the old 600000', sandbox.jawnosWindowsPrefetchRetry(), 600000);

// The stored-shell decision is the data marker, not the class.
const marked = { getAttribute: function (n) { return n === 'data-stored-shell' ? '1' : null; } };
const plain = { getAttribute: function () { return null; } };
eq('a marked clone is a stored shell', sandbox.jawnosWindowStoredShell(marked), true);
eq('an unmarked window is not', sandbox.jawnosWindowStoredShell(plain), false);

process.exit(failures ? 1 : 0);
JS
	close $fh;

	my $out = `$node "$harness" "$root/public/js/manager/windows.js" "$root/public/js/manager/windows/02_fit.js" "$root/public/js/manager/windows/07_prefetch.js" 2>&1`;
	my $rc = $? >> 8;
	diag($out) if $rc;
	is($rc, 0, 'the CSS value moves the geometry and the decisions read data');
}

done_testing();

# tests-for: public/js/manager/printer_common.js public/js/manager/inventory.js public/js/manager/inventory/01_charts_evaluation.js public/js/manager/budget.js public/js/manager/budget/02_runway.js
# covers:    A chart canvas keeps the pixel size it was drawn at, so resizing the
#            browser window or a panel inside the desk stretched it. The shared
#            jawnosCanvasResizeWatch helper observes the canvas's parent (never
#            the canvas, whose backing-store change must not feed back), debounces
#            the redraw, skips a hidden panel and an unchanged CSS size, and keeps
#            the latest draw callback. The Inventory trend, bars and share wheel
#            and both Budget charts register their draws with it; the Budget
#            chunk's older window-only handler is gone.

use strict;
use warnings;

use FindBin;
use lib "$FindBin::Bin/lib", "t/lib";
use Test::More;
use RepoSource qw(js_source);

my $shared = js_source('public/js/manager/printer_common.js');
my $inventory = js_source('public/js/manager/inventory.js');
my $budget = js_source('public/js/manager/budget.js');

# ---- the shared helper -----------------------------------------------------
like($shared, qr/function jawnosCanvasResizeWatch\(canvas, draw\)/,
	'the shared helper takes a canvas and its draw callback');
like($shared, qr/new ResizeObserver\(/, 'the helper observes container size changes');
like($shared, qr/canvas\.parentNode/, 'the helper watches the canvas parent');
like($shared, qr/jawnosCanvasObserver\.observe\(parent\)/, 'the parent is the observed element');
unlike($shared, qr/\.observe\(canvas\)/, 'the canvas itself is never observed');
like($shared, qr/chart\.draw = draw;/, 'the latest draw callback replaces the old one');
like($shared, qr/setTimeout\(jawnosCanvasRedraw, 80\)/, 'redraws are debounced');
like($shared, qr/window\.addEventListener\('resize', jawnosCanvasSchedule\)/,
	'a window resize is the fallback');
like($shared, qr/if \(!size\.wide \|\| !size\.tall\) \{ continue; \}/,
	'a hidden panel is skipped');
like($shared, qr/size\.wide === chart\.wide && size\.tall === chart\.tall/,
	'an unchanged CSS size is skipped');
like($shared, qr/jawnosCanvasObserver\.unobserve/, 'a closed panel loses its observer');

# ---- the inventory drawings -------------------------------------------------
like($inventory, qr/jawnosCanvasResizeWatch\(g, function\(\) \{ statisticGrapher\(data, canvasId, mark\); \}\)/,
	'the inventory trend registers its draw');
like($inventory, qr/jawnosCanvasResizeWatch\(g, function\(\) \{ statisticBars\(data, unit\); \}\)/,
	'the inventory bars register their draw');
like($inventory, qr/jawnosCanvasResizeWatch\(g, function\(\) \{ statisticPie\(data, unit, mode\); \}\)/,
	'the inventory share wheel registers its draw');
like($inventory, qr/window\.devicePixelRatio/, 'the inventory drawings keep the device-pixel ratio');

# ---- the budget drawings ----------------------------------------------------
like($budget, qr/jawnosCanvasResizeWatch\(g, function\(\) \{/,
	'the statement chart registers its draw');
like($budget, qr/if \(budgetChartResponse\) \{ budgetAccountCanvasWriter\(budgetChartResponse\); \}/,
	'the statement chart redraws from the latest answer');
like($budget, qr/jawnosCanvasResizeWatch\(g, budgetRunwayPaint\)/,
	'the runway chart registers its draw');
like($budget, qr/window\.devicePixelRatio/, 'the budget drawings keep the device-pixel ratio');
unlike($budget, qr/budgetChartResizeTimer/,
	'the old window-only budget resize handler is gone');

done_testing();

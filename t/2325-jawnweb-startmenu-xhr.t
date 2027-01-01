# tests-for: public/js/manager/manager/05_start_menu.js
# covers:    the start-menu open path's cross-file helpers are typeof-guarded:
#            startMenuRender (XHR success) and startMenuShowShipped (XHR error
#            fallback) both call taskbar.js's jawnosStartMenuPlace, and
#            startMenuRender also calls the chunk/windows helpers
#            assistantIconInitializer and taskbarDisplayer. A missing helper was
#            reported as a non-callable value at startMenuRender on the QA box
#            (job 00001034); lazy.js installs the app-entry stubs as functions
#            (lazy.js:308-319), so the guards keep a half-loaded bundle from
#            aborting the menu open.

use strict;
use warnings;

use Cwd qw(abs_path);
use FindBin;
use File::Slurp qw(read_file);
use Test::More;

my $root = abs_path("$FindBin::Bin/..");
my $src = read_file("$root/public/js/manager/manager/05_start_menu.js");

# the function text, up to the next top-level closing brace line
my ($render) = $src =~ /(^function startMenuRender\(html, st\) \{.*?^\})/ms;
my ($shipped) = $src =~ /(^function startMenuShowShipped\(st, focus_on_open\) \{.*?^\})/ms;
ok(defined $render, 'startMenuRender is defined in 05_start_menu.js');
ok(defined $shipped, 'startMenuShowShipped is defined in 05_start_menu.js');

like($render, qr/typeof jawnosStartMenuPlace == 'function'\) \{ jawnosStartMenuPlace\(\); \}/,
	'startMenuRender guards the taskbar.js placer before calling it');
like($shipped, qr/typeof jawnosStartMenuPlace == 'function'\) \{ jawnosStartMenuPlace\(\); \}/,
	'startMenuShowShipped guards the taskbar.js placer before calling it');
unlike($src, qr/(?<!typeof )[^\n]*^\s*jawnosStartMenuPlace\(\);/m,
	'no unguarded jawnosStartMenuPlace() call remains');

like($render, qr/typeof assistantIconInitializer == 'function'\) \{ assistantIconInitializer\(\); \}/,
	'startMenuRender guards the lazily loaded assistant icon helper');
like($render, qr/typeof taskbarDisplayer == 'function'\) \{ taskbarDisplayer\(\); \}/,
	'startMenuRender guards the windows.js taskbar helper');

like($src, qr/url: '\/manager\/start_menu'/, 'startMenuToggle still fetches /manager/start_menu');
like($src, qr/error: function\(\) \{.*?startMenuShowShipped\(st, focus_on_open\);/s,
	'a failed start-menu fetch still falls back to the shipped panel');

# lazy.js keeps its stubs callable (a non-function stub would be the "value is not
# callable" at startMenuRender, job 00001034)
my $lazy = read_file("$root/public/js/manager/lazy.js");
like($lazy, qr/var stub = function \(\) \{/, 'lazy.js installs app-entry stubs as functions');

# job 00001110: start-menu open cost (3.66 s dispatch) -- listify uses one cached
# row template (clone per icon), labels and keys are precomputed, the sort reads
# the cached label via direct getAttribute instead of jQuery queries per compare,
# and the view builds one key map instead of scanning every row per favourite or
# recent key.
my ($listify) = $src =~ /(^function startMenuListify\(\) \{.*?^\})/ms;
my ($sort) = $src =~ /(^function startMenuSort\(main\) \{.*?^\})/ms;
like($listify, qr/startMenuRowTemplate\.clone\(\)/, 'listify clones one cached row template per icon');
unlike($listify, qr/\$\('<div class="start_menu_item"><\/div>'\)/, 'listify no longer parses a fresh row HTML string per icon');
unlike($listify, qr/\$\('<button type="button" class="start_menu_item_open/, 'listify no longer parses per-icon button HTML');
like($listify, qr/data-start-menu-label/, 'listify precomputes the row label attribute');
like($listify, qr/document\.createDocumentFragment\(\)/, 'listify appends rows through one fragment');
unlike($listify, qr/startMenuSort\(main\);/, 'listify leaves the single sort to startMenuView');
like($sort, qr/keyed\[i\] = \{ el: el, label: String\(label\)\.toLowerCase\(\) \}/, 'sort precomputes each row label once');
like($sort, qr/getAttribute\('data-start-menu-label'\)/, 'sort reads the cached label with getAttribute');
like($src, qr/var by_key = \{\};/, 'startMenuView builds one row-key map');
like($src, qr/var found = by_key\[key\];/, 'favourites and recent lookups use the row-key map');
unlike($src, qr/all_group\.find\('\.start_menu_item'\)\.filter\(function \(\) \{\s*return startMenuRowKey/, 'no per-key full row scan remains');
like($src, qr/if \(!wanted\[app\]\) \{ return; \}/, 'hide-private only queries the hidden app ids');
like($src, qr/data-start-menu-label/, 'startMenuNativeSync sets the cached row label too');

done_testing();

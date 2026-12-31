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

done_testing();

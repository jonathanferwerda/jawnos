# tests-for: public/js/manager/windows.js public/js/manager/windows/01_storage.js public/js/manager/manager/09_app_back.js
# covers:    one window per workspace by default. A start-menu press on a
#           singleton app adopts the live copy already on the desk, so it
#           raises and refreshes instead of appending a second. The multi map
#           names the apps allowed a second window, and an opener's New Window
#           action suppresses the fallback for that render.

use strict;
use warnings;

use FindBin;
use lib "$FindBin::Bin/lib", "t/lib";
use Test::More;
use File::Slurp qw(read_file);
use RepoSource;

my $root = repo_root();
my $windows = read_file("$root/public/js/manager/windows.js");
my $storage_js = read_file("$root/public/js/manager/windows/01_storage.js");
my $centre_writer = read_file("$root/public/js/manager/manager/09_app_back.js");
my $doc = read_file("$root/docs/workspace-per-window-apps.md");

# --- the multi map: only apps whose window owns independent work ------------
my ($multi_body) = $windows =~ /var JAWNOS_WINDOW_MULTI = \{(.*?)\};/s;
ok(defined $multi_body, 'windows.js declares the JAWNOS_WINDOW_MULTI map');

my %multi = map { /^\s*([A-Za-z0-9_]+)\s*:/ ? ($1 => 1) : () } split /,/, ($multi_body || '');
my @multi_apps = qw(terminal folders office office_app chat email editor ide internet web notes tasks people);
for my $app (@multi_apps) {
	ok($multi{$app}, "the multi map lets $app hold more than one window");
}
my @single_apps = qw(music pen mailbox marker weather sound phone clock studio stage synth);
for my $app (@single_apps) {
	ok(!$multi{$app}, "the multi map leaves $app one window per workspace");
}

# --- jawnosWindowMulti reads that one map -----------------------------------
like($windows, qr/function jawnosWindowMulti\(app\) \{ return !!JAWNOS_WINDOW_MULTI\[String\(app \|\| ''\)\]; \}/,
	'jawnosWindowMulti reads the map rather than a second list');

# --- the live copy a singleton press wants ----------------------------------
like($windows, qr/function jawnosWindowSingletonWindow\(app, terminal, instance, desk\)/,
	'jawnosWindowSingletonWindow finds the live copy of a singleton app');
like($windows, qr/if \(el\.getAttribute\('data-stored-shell'\) === '1'\) \{ continue; \}/,
	'and skips a stored shell, leaving it to the restore adoption');
like($windows, qr/if \(!here && typeof jawnosWorkspaceActiveId == 'function'\) \{ here = jawnosWorkspaceActiveId\(\); \}/,
	'and prefers the active desk when the render names none');

# --- windowMaker takes options and gates the fallback on them ----------------
like($windows, qr/function windowMaker\(response, fragment, refreshWin, options\)/,
	'windowMaker takes the opener options');
like($windows, qr/if \(!refreshId && !jawnosWindowMulti\(shell_app\) && !\(options && options\.new_window\)\) \{/,
	'so the singleton fallback runs only for an unmapped app and not for a New Window action');
like($windows, qr/var singleton_win = jawnosWindowSingletonWindow\(shell_app, shell_terminal, shell_instance, shell_desk\);/,
	'and adopts the live copy of that app, instance and desk');

# --- centreViewWriter forwards the opener's options -------------------------
like($centre_writer, qr/function centreViewWriter\(response, refreshWin, options\)/,
	'centreViewWriter takes the opener options');
like($centre_writer, qr/windowMaker\(response, windowResponseFragment\(response\), refreshWin \|\| null, options \|\| null\);/,
	'and forwards them to windowMaker');

# --- appWindowOpenerNow forwards v.new_window on both paths -----------------
my $new_window_forwards = () = $storage_js =~
	/centreViewWriter\(response, shell_win\.length \? shell_win : null, v\.new_window \? \{ new_window: true \} : null\);/g;
is($new_window_forwards, 2,
	'both appWindowOpenerNow paths forward v.new_window through centreViewWriter');

# --- the doc states the policy it is enforced by ----------------------------
like($doc, qr/^## Instance policy/m, 'the doc states the one-copy-per-workspace policy');
like($doc, qr/^### Multi-instance$/m, 'and lists the multi-instance apps');
like($doc, qr/^### Multi on request$/m, 'and the apps that take a second copy on request');
like($doc, qr/^### One per workspace$/m, 'and the apps that stay one per workspace');
like($doc, qr/\bJAWNOS_WINDOW_MULTI\b/, 'and names the allowlist that enforces it');

done_testing();

# tests-for: public/js/manager/windows.js public/js/manager/windows/01_storage.js public/js/manager/manager/09_app_back.js public/js/manager/taskbar_edit/01_window_events.js public/js/manager/keyboard.js public/js/manager/measures.js public/js/manager/desk.js public/js/manager/folders/01_view_and_commands.js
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
my $events = read_file("$root/public/js/manager/taskbar_edit/01_window_events.js");
my $keyboard = read_file("$root/public/js/manager/keyboard.js");
my $measures = read_file("$root/public/js/manager/measures.js");
my $desk = read_file("$root/public/js/manager/desk.js");
my $folders_cmds = read_file("$root/public/js/manager/folders/01_view_and_commands.js");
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
like($windows, qr/var new_window_intent = !!\(\(options && options\.new_window\) \|\| jawnosWindowNewWindowIntent\(shell_app\)\);/,
	'windowMaker reads a New Window option or a queued New Window intent');
like($windows, qr/if \(!refreshId && !jawnosWindowMulti\(shell_app\) && !new_window_intent\) \{/,
	'so the singleton fallback runs only for an unmapped app with no New Window intent');
like($windows, qr/if \(new_window_intent\) \{ jawnosWindowNewWindowConsume\(shell_app\); \}/,
	'and the intent is consumed once the render has read it');
like($windows, qr/var singleton_win = jawnosWindowSingletonWindow\(shell_app, shell_terminal, shell_instance, shell_desk\);/,
	'and adopts the live copy of that app, instance and desk');

# --- centreViewWriter forwards the opener's options -------------------------
like($centre_writer, qr/function centreViewWriter\(response, refreshWin, options\)/,
	'centreViewWriter takes the opener options');
like($centre_writer, qr/windowMaker\(response, windowResponseFragment\(response\), refreshWin \|\| null, options \|\| null\);/,
	'and forwards them to windowMaker');

# --- appWindowOpenerNow forwards v.new_window on both paths -----------------
my $new_window_forwards = () = $storage_js =~
	/centreViewWriter\((?:response|html), shell_win\.length \? shell_win : null, v\.new_window \? \{ new_window: true \} : null\);/g;
is($new_window_forwards, 2,
	'both appWindowOpenerNow paths forward v.new_window through centreViewWriter');

# --- the multi-on-request map: a press reuses the copy, the menu offers New --
my ($on_request_body) = $windows =~ /var JAWNOS_WINDOW_MULTI_ON_REQUEST = \{(.*?)\};/s;
ok(defined $on_request_body, 'windows.js declares the JAWNOS_WINDOW_MULTI_ON_REQUEST map');
my %on_request = map { /^\s*([A-Za-z0-9_]+)\s*:/ ? ($1 => 1) : () } split /,/, ($on_request_body || '');
my @on_request_apps = qw(gallery relational budget travel measures market store warehouse);
for my $app (@on_request_apps) {
	ok($on_request{$app}, "the multi-on-request map lets $app take a second window on request");
}

# --- jawnosWindowNewWindowAllowed reads both maps ---------------------------
like($windows, qr/function jawnosWindowNewWindowAllowed\(app\) \{/,
	'a New Window action is allowed only for an app the maps name');
like($windows, qr/return !!\(JAWNOS_WINDOW_MULTI\[app\] \|\| JAWNOS_WINDOW_MULTI_ON_REQUEST\[app\]\);/,
	'and it reads both the multi and multi-on-request maps');

# --- jawnosWindowNewWindow asks the opener for a fresh copy -----------------
like($windows, qr/function jawnosWindowNewWindow\(app, timestamp\) \{/,
	'the window menu has a New Window action');
like($windows, qr/appWindowOpener\(app, jawnosWindowTimestamp\(\), \{ visible: 'yes', new_window: true \}\);/,
	'which asks the opener for a fresh copy with new_window set');

# --- the queue that carries a bespoke opener a New Window press -------------
like($windows, qr/var windowTiledNewWindowApp = \{\};/,
	'a per-app queue carries a bespoke opener a New Window press it cannot take as an option');
like($windows, qr/function jawnosWindowNewWindowRequest\(app\) \{/,
	'a request queues one app');
like($windows, qr/function jawnosWindowNewWindowIntent\(app\) \{/,
	'windowMaker reads whether a press is pending');
like($windows, qr/function jawnosWindowNewWindowConsume\(app\) \{/,
	'and consumes it so it captures only one render');
like($windows, qr/now - list\[0\]\.at > 15000/,
	'a stale press expires after fifteen seconds');

# --- the window menu's New window row and its handler ----------------------
like($events, qr/context\.append\(row\('win_new', jawnosT\('New window'\)\)\);/,
	'a window menu offers a New window row when the app allows one');
like($events, qr/else if \(act == 'win_new'\) \{/,
	'and a press on that row opens the second copy');
like($events, qr/if \(typeof jawnosWindowNewWindow == 'function'\) \{ jawnosWindowNewWindow\(napp, nts\); \}/,
	'calling jawnosWindowNewWindow with the app and its stamp');

# --- the taskbar opens the window behind a parked tile ---------------------
like($events, qr/var win_el = stamp \? \$\('#window_' \+ stamp\) : \$\('\.wind\[app="' \+ win\.attr\('app'\) \+ '"\]'\)\.first\(\);/,
	'the taskbar resolves the window behind a parked tile');
like($events, qr/jawnosWindowMenuAt\(win_el, e\.clientX, e\.clientY\);/,
	'and opens that window\'s own menu, New window included');

# --- a dock face opens the window's own menu -------------------------------
like($keyboard, qr/function jawnosDockIconWindow\(icon\) \{/,
	'a dock face resolves the window behind it');
like($keyboard, qr/var open_win = jawnosDockIconWindow\(icon\);/,
	'and an open face uses it');
like($keyboard, qr/var wm = jawnosWindowMenuBuild\(\$\(open_win\)\);/,
	'to build the window\'s own menu, New window included');

# --- a restore treats a New Window record as a fresh copy -------------------
like($storage_js, qr/if \(v\.new_window && typeof jawnosWindowNewWindowRequest == 'function'\) \{\s*jawnosWindowNewWindowRequest\(i\);/s,
	'windowRestorer queues a New Window record for its bespoke opener');
like($storage_js, qr/measuresOpener\(timestamp, null, v\.new_window \? 1 : 0\);/,
	'Measures restores a New Window record as a fresh copy');
like($storage_js, qr/budgetInit\(null, null, \{ fresh: v\.new_window \? 1 : 0 \}\);/,
	'Budget restores a New Window record as a fresh copy');
like($storage_js, qr/foldersOpener\(\{ window_id: \(v && v\.window_id\) \|\| '', new_window: v\.new_window \? 1 : 0 \}\);/,
	'Folders restores a New Window record as a fresh copy');
like($storage_js, qr/else if \(i == 'office_app' \|\| i == 'office'\) \{\s*if \(typeof officeOpener === 'function'\) \{ officeOpener\(timestamp\); \}/s,
	'Office restores a New Window record through its own opener');
like($measures, qr/function measuresOpener\(timestamp, el, new_window\) \{/,
	'measuresOpener takes a New Window flag');
like($measures, qr/var refresh_win = \(from\.length && !new_window\) \? from : null;/,
	'and a fresh copy gets no refresh target, so it appends instead of replacing');

# --- the doc states the policy it is enforced by ----------------------------
like($doc, qr/^## Instance policy/m, 'the doc states the one-copy-per-workspace policy');
like($doc, qr/^### Multi-instance$/m, 'and lists the multi-instance apps');
like($doc, qr/^### Multi on request$/m, 'and the apps that take a second copy on request');
like($doc, qr/^### One per workspace$/m, 'and the apps that stay one per workspace');
like($doc, qr/\bJAWNOS_WINDOW_MULTI\b/, 'and names the allowlist that enforces it');

like($keyboard, qr/function jawnosDockAppKey\(key\) \{/,
	'a dock window key drops the desk suffix before the app lookup');
like($keyboard, qr/var at = key\.indexOf\('\@'\);\s*return at >= 0 \? key\.slice\(0, at\) : key;/s,
	'so app:relational@ws-main resolves as relational, not as a missing app');
like($keyboard, qr/screen\.byApp\.get\(jawnosDockAppKey\(key\)\);/,
	'and both the dock state and the window resolver use that app key');


# --- the start-menu and desk surfaces offer the same row --------------------
like($keyboard, qr/function jawnosDockAppToggleRow\(app, hint, src\)/,
	'the start menu and dock share one add/remove row');
like($keyboard, qr/var open_win = \(typeof jawnosWindowSingletonWindow == 'function'\) \? jawnosWindowSingletonWindow\(app\) : null;/,
	'the start-menu right-click resolves an open app');
like($keyboard, qr/var menu = jawnosWindowMenuBuild\(\$\(open_win\)\);/,
	'and shows that app\'s window menu');
like($keyboard, qr/menu\.prepend\(jawnosDockAppToggleRow\(app, img\.attr\('hint'\) \|\| app, img\.attr\('src'\) \|\| ''\)\)/,
	'with the dock add/remove row above it');
like($desk, qr/var open_win = \(typeof jawnosWindowSingletonWindow == 'function'\) \? jawnosWindowSingletonWindow\(app\) : null;/,
	'the desk app menu resolves an open app too');
like($desk, qr{menu\.append\(deskAppMenuRow\('new_window', jawnosT\('New window'\), '/images/make believe/renew\.png'\)\);},
	'and offers New window for an app that allows it');
like($folders_cmds, qr/else if \(command == 'new_window'\) \{\s*if \(st\.app && typeof jawnosWindowNewWindow == 'function'\) \{ jawnosWindowNewWindow\(st\.app, ''\); \}/s,
	'and the command opens the second copy');

like($desk, qr/\(document\)\.on\('contextmenu', '\.desk_place', function\(e\) \{\s*e\.preventDefault\(\);\s*e\.stopPropagation\(\);\s*e\.stopImmediatePropagation\(\);/s,
	'a desk place menu stops the global folders closer');
like($desk, qr/\(document\)\.on\('contextmenu', '\.desk_app', function\(e\) \{\s*e\.preventDefault\(\);\s*e\.stopImmediatePropagation\(\);/s,
	'and so does the desk app menu, so its New window row survives');

done_testing();

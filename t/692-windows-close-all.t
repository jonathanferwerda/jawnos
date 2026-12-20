# tests-for: public/js/manager/windows/03_stack.js public/js/chunks/console_router.js public/js/manager/manager/05_start_menu.js public/js/manager/help.js
# covers:    Closing every window at once, and opening the start menu, from the
#           console. jawnAppWindowsCloseAll() takes the open .wind set before the
#           first press and closes each by its own close button, named by
#           timestamp, because a farewell keeps a window on the page and a
#           second press on the front window would be refused. The console
#           router exposes appWindowsCloseAll, startMenuToggle and musicTheatre
#           without dropping any existing action.

use strict;
use warnings;

use FindBin;
use lib "$FindBin::Bin/lib", "t/lib";
use Test::More;
use File::Slurp qw(read_file);
use RepoSource;

my $root = repo_root();

sub source {
	my ($rel) = @_;
	return read_file("$root/$rel");
}

my $stack = source('public/js/manager/windows/03_stack.js');
my $router = source('public/js/chunks/console_router.js');
my $menu = source('public/js/manager/manager/05_start_menu.js');

# ---- close all -------------------------------------------------------------
like($stack, qr/function jawnAppWindowsCloseAll\(app\)/, 'the stack defines a close-all helper');
like($stack, qr/function jawnAppWindowCloser\(app, timestamp\)/, 'the closer can name one window by timestamp');
like($stack, qr/\.wind\[app=/, 'a single app can be cleared on its own');

# The set is taken once: the helper walks a snapshot, names each window, and
# counts the presses. Walking `.wind` while it shrinks would meet the front
# window again while its farewell still plays.
my ($close_all) = $stack =~ /(function jawnAppWindowsCloseAll\(app\).*?\n\})/s;
ok($close_all, 'the close-all body is found');
like($close_all, qr/\.toArray\(\)/, 'the open windows are captured before the first press');
like($close_all, qr/for \(var i = windows\.length - 1; i >= 0; i--\)/, 'each captured window is visited once');
like($close_all, qr/jawnAppWindowCloser\(\$\(windows\[i\]\)\.attr\('app'\), \$\(windows\[i\]\)\.attr\('timestamp'\)\)/,
	'each window is closed by its app and timestamp');

# ---- the console actions ---------------------------------------------------
like($router, qr/appWindowsCloseAll:\s*function/, 'the console exposes appWindowsCloseAll');
my ($close_cmd) = $router =~ /(appWindowsCloseAll:\s*function.*?\n\t\})/s;
ok($close_cmd, 'the console close-all action body is found');
like($close_cmd, qr/jawnAppWindowsCloseAll\(/, 'it calls the stack helper');
like($router, qr/appWindowCloser:\s*function/, 'the single-window console action is intact');

# The Guide's close_windows verb calls the same stack helper. It used to
# check for a global appWindowsCloseAll (the console command's name, never a
# function), so the verb always declined and the model narrated a refusal.
my $help_js = source('public/js/manager/help.js');
like($help_js, qr/typeof jawnAppWindowsCloseAll === 'function'/,
	'the guide close_windows verb looks for the stack helper');
like($help_js, qr/jawnAppWindowsCloseAll\(target\)/,
	'and calls it with the window to close');

# ---- the bird clears the desk for real ------------------------------------
# The bird used to remove `.wind` directly: app teardown never ran (the Music
# player and its Android keepalive kept going with no window on the page), the
# house roster kept naming the window, and the next tap had nothing to clear.
my ($bird) = $menu =~ /(function close_all\(\) \{.*?\n\})/s;
ok($bird, 'the bird handler is found');
like($bird, qr/\.find\('\.close_button'\)/, 'the bird presses each window\'s own close button');
like($bird, qr/button\.trigger\('click'\)/, 'through the real close path');
like($bird, qr/el\.jawnosCloseEnd\(\)/, 'finishing any farewell at once');
like($bird, qr/windowCloseTearDown\(ts, win\)/, 'and tearing down a window with no close button');
like($bird, qr/jawnosAppTeardown/, 'then sweeping the teardown registry for ghost players');
like($bird, qr/jawnosWorkspaceRosterClear\(\)/, 'clearing this machine\'s house rosters');
like($bird, qr/browser_tab_id: sessionStorage\.getItem\('browser_tab_id'\)/,
	'sending the tab id so the server clears its saved window list');
unlike($bird, qr/\['#left_view','\.wind'/, 'the bare .wind remove is gone');

my $controller = source('lib/JawnOS/Controller/manager_misc2.pm');
my ($close_route) = $controller =~ /(sub action_7783 \{.*?\n\})/s;
ok($close_route, 'the server bird action is found');
like($close_route, qr/update websockets set windows = \?/, 'the action clears the tab\'s saved window list');
like($close_route, qr/browser_tab_id = \? and ticket_uuid = \?/, 'only for that tab and ticket');

# startMenuToggle is a global function; the console now names it too so a
# spoken or scripted turn can open the menu.
like($menu, qr/^function startMenuToggle\(data\)/m, 'the start menu toggle is a global function');
like($router, qr/startMenuToggle:\s*function/, 'the console exposes startMenuToggle');
my ($menu_cmd) = $router =~ /(startMenuToggle:\s*function.*?\n\t\})/s;
ok($menu_cmd, 'the console start-menu action body is found');
like($menu_cmd, qr/typeof startMenuToggle === 'function'/, 'it calls the global toggle');

# The music agent defines musicTheatreSet; the router only calls it when present.
like($router, qr/musicTheatre:\s*function/, 'the console exposes musicTheatre');
my ($theatre_cmd) = $router =~ /(musicTheatre:\s*function.*?\n\t\})/s;
ok($theatre_cmd, 'the console theatre action body is found');
like($theatre_cmd, qr/typeof musicTheatreSet === 'function'/, 'it waits for the music window to define the setter');
like($theatre_cmd, qr/musicTheatreSet\(a\[0\]\)/, 'it passes the theatre name through');

done_testing();
# tests-for: desktop/jawnos_desktop/shell.py desktop/tests/test_shell_notices.py docs/desktop-wayland.md lib/JawnOS/Controller/manager_misc6.pm lib/JawnOS/Routes/manager_misc6.pm public/js/chunks/console_router.js
# covers:    native JawnOS notifications in the Sway session bar: the
#            layer-shell toast surface is anchored top-right with no exclusive
#            zone, the worker polls /manager/notifications/status, the first
#            batch seeds history, and only new notices are shown.

use strict;
use warnings;

use FindBin;
use lib "$FindBin::Bin/lib", "t/lib";
use Test::More;
use File::Slurp qw(read_file);
use JawnOSTest;

my $root = root();
my $python = $ENV{'PYTHON'} || 'python3';
my $src = read_file("$root/desktop/jawnos_desktop/shell.py");
my $doc = read_file("$root/docs/desktop-wayland.md");
my $ctrl = read_file("$root/lib/JawnOS/Controller/manager_misc6.pm");
my $routes = read_file("$root/lib/JawnOS/Routes/manager_misc6.pm");
my $console = read_file("$root/public/js/chunks/console_router.js");

{
	my $out = qx{cd "$root" && "$python" -m unittest discover -s desktop/tests -p 'test_shell_notices.py' 2>&1};
	is($? >> 8, 0, 'the notification unit tests pass');
	unlike($out, qr/FAILED|ERROR/, 'the notification unit suite has no failures');
}

like($src, qr/def notice_key\(notice\):/, 'a notice has one stable key');
like($src, qr/def unseen_notices\(notifications, seen\):/, 'only unseen notices are selected');
like($src, qr/class ToastWindow\(QWidget\):/, 'the native notification surface is a Qt window');
like($src, qr/ANCHOR_TOP \| _LAYER_SHELL\.ANCHOR_RIGHT/, 'it anchors to the top-right corner');
like($src, qr/zone=0, layer=_LAYER_SHELL\.LAYER_TOP/, 'with no exclusive zone, in the top layer');
like($src, qr{/manager/notifications/status}, 'the worker polls the notification status route');
like($src, qr/if not self\._notices_seeded:/, 'the first batch seeds history instead of replaying it');
like($src, qr/self\.signals\.notices\.connect\(self\.apply_notices\)/, 'the worker hands notices to the GUI');
like($doc, qr/Native JawnOS notifications/, 'the desktop plan records the native notification decision');

# A native card press is a door: the bar asks the Manager to broadcast the
# same console command the in-page notice card uses to open the app.
like($src, qr/def open_notice\(self, notice\):/, 'the bar opens the app a notice names');
like($src, qr{post_form\("/manager/notifications/open",}, 'through the notification-open route');
like($src, qr/self\._on_open\(self\._notice\)/, 'a press on a native card calls the opener');
like($ctrl, qr/^sub action_25153 \{/m, 'the route action exists');
like($ctrl, qr/&Websocket::console_command\('notificationOpen', \$app, \$timestamp\)/,
	'and broadcasts the notificationOpen console command');
like($routes, qr{\[25153, 'post', '/manager/notifications/open', 'action_25153'\]},
	'and is registered');
like($console, qr/notificationOpen: function \(a\)/, 'the page console router handles it');
like($console, qr/jawnosNotificationOpener\(String\(a\[0\] \|\| ''\), Number\(a\[1\]\) \|\| Date\.now\(\)\)/,
	'opening the same appointment window as an in-page notice');
unlike($doc, qr/Still open: clicking a card opens its app/,
	'the desktop plan no longer lists the card press as open');

done_testing();

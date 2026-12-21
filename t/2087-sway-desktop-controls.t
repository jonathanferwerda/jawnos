# tests-for: desktop/wayland/sway.conf desktop/jawnos_desktop/cli.py lib/JawnOS/Routes/manager_misc4.pm lib/JawnOS/Controller/manager_misc4.pm public/js/chunks/console_router.js t/lib/console_router_matrix.js perl/help/topics_features.pl docs/desktop-wayland.md
# covers:    the Super key toggles the JawnOS start menu on Sway: the sway
#            binding calls jawnosctl start-menu, the CLI POSTs the toggle route,
#            the route broadcasts the startMenu console command, and the page
#            runs startMenuToggle().

use strict;
use warnings;

use FindBin;
use lib "$FindBin::Bin/lib", "t/lib";
use Test::More;
use File::Slurp qw(read_file);

my $root = "$FindBin::Bin/..";
my $sway = read_file("$root/desktop/wayland/sway.conf");
my $routes = read_file("$root/lib/JawnOS/Routes/manager_misc4.pm");
my $controller = read_file("$root/lib/JawnOS/Controller/manager_misc4.pm");
my $router = read_file("$root/public/js/chunks/console_router.js");
my $matrix = read_file("$root/t/lib/console_router_matrix.js");
my $cli = read_file("$root/desktop/jawnos_desktop/cli.py");
my $help = read_file("$root/perl/help/topics_features.pl");
my $doc = read_file("$root/docs/desktop-wayland.md");

like($sway, qr/^bindsym --release Super_L exec \$jawnos\/desktop\/jawnosctl start-menu$/m,
	'a Super tap toggles the JawnOS start menu');
unlike($sway, qr/^\s*(?:exec\b.*)?xcape\b/m, 'the XFCE xcape hook is not started');
like($routes, qr/\[48606,\s*'post',\s*'\/manager\/start_menu\/toggle',\s*'action_48606'\]/,
	'the toggle route is registered');
like($controller, qr/^sub action_48606\s*\{.*?Websocket::send\('server'.*?console_command\('startMenu'\)/ms,
	'the route broadcasts the startMenu console command');
like($router, qr/^\tstartMenu:\s*function\s*\(a\)\s*\{.*?startMenuToggle\(\)/ms,
	'the console router runs the page start menu toggle');
like($matrix, qr/cmd:'startMenu'/, 'the console router matrix covers startMenu');
like($cli, qr/^def cmd_start_menu\b/m, 'jawnosctl has a start-menu command');
like($cli, qr{/manager/start_menu/toggle}, 'the command POSTs the toggle route');
like($cli, qr/post_form\("\/manager\/start_menu\/toggle", \{"toggle": 1\}\)/,
	'with a non-empty form body so the manager client uses POST, not GET');
like($cli, qr/sub\.add_parser\("start-menu"/, 'the CLI exposes start-menu');
like($help, qr/Sway desktop a Super tap opens or closes the same menu/,
	'the start menu help topic names the Sway Super key');
like($doc, qr/Super opens the JawnOS start menu/i, 'the desktop plan records the decision');

done_testing();

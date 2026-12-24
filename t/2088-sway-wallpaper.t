# tests-for: desktop/jawnos_desktop/wallpaper.py desktop/jawnos-wallpaper desktop/jawnos_desktop/usage.py desktop/install.sh desktop/wayland/sway.conf lib/JawnOS/Routes/manager_display_app.pm lib/JawnOS/Controller/manager_display_app.pm desktop/tests/test_wallpaper.py docs/desktop-wayland.md
# covers:    jawnos-wallpaper keeps swaybg on JawnOS's Display pick; the route
#            exposes the pick as JSON and the desktop helper polls it.

use strict;
use warnings;

use FindBin;
use lib "$FindBin::Bin/lib", "t/lib";
use Test::More;
use File::Slurp qw(read_file);
use JawnOSTest;

my $root = root();
my $python = $ENV{'PYTHON'} || 'python3';
my $wall = read_file("$root/desktop/jawnos_desktop/wallpaper.py");
my $routes = read_file("$root/lib/JawnOS/Routes/manager_display_app.pm");
my $controller = read_file("$root/lib/JawnOS/Controller/manager_display_app.pm");
my $usage = read_file("$root/desktop/jawnos_desktop/usage.py");
my $install = read_file("$root/desktop/install.sh");
my $sway = read_file("$root/desktop/wayland/sway.conf");

# --- Python unit tests ------------------------------------------------------
{
	my $out = qx{cd "$root" && "$python" -m unittest discover -s desktop/tests -p 'test_wallpaper.py' 2>&1};
	my $rc = $? >> 8;
	is($rc, 0, 'the wallpaper unit tests pass');
	unlike($out, qr/FAILED|ERROR/, 'the wallpaper unit suite has no failures');
}

# --- routes and JSON --------------------------------------------------------
like($routes, qr/\[99903,\s*'get',\s*'\/manager\/display\/pick',\s*'action_99903'\]/,
	'the display pick route is registered');
like($controller, qr/^sub action_99903\s*\{.*?wallpaper_pick.*?background_colour/ms,
	'the route answers with the pick and background colour');
like($usage, qr/^\s+def get_bytes\(self, path/m, 'ManagerClient can GET a picture as bytes');
like($usage, qr/^\s+def get_json\(self, path/m, 'ManagerClient can GET a JSON answer');

# --- the session ------------------------------------------------------------
like($sway, qr/^exec --no-startup-id \$jawnos\/desktop\/jawnos-wallpaper$/m,
	'the Sway session starts jawnos-wallpaper');
unlike($sway, qr/^exec --no-startup-id swaybg\b/m,
	'the session no longer pins one static swaybg');
like($install, qr/chmod \+x .*"\$DEST\/jawnos-wallpaper"/, 'the installer marks the helper executable');
like($install, qr/for tool in .*\bjawnos-wallpaper\b/, 'the installer links jawnos-wallpaper');
like($wall, qr/def swaybg_argv/, 'the helper plans the swaybg command');
like($wall, qr{/manager/display/pick}, 'the helper polls the display pick route');
like($wall, qr/def pick_key/, 'an unchanged pick is a no-op');
like($wall, qr/def answer_key/, 'one answer maps to its pick key');
like($wall, qr/def is_current\(self, answer\)/, 'and an unchanged pick counts as current');
like($wall, qr/return 0 if changed or sync\.is_current\(answer\) else 1/,
	'so --once exits 0 when the pick is already applied');
like($wall, qr/def ppm_argv/, 'the helper can convert a picture to the PPM the compositor reads');
like($wall, qr/compositor_client\.available\(\)/, 'it detects the JawnOS compositor');
like($wall, qr/background_image\(\{0,1\)|background_image\(/, 'and feeds the compositor background');
like($wall, qr/background_colour\(/, 'or its plain colour');
like($wall, qr/from \. import compositor_ipc as compositor_client/, 'through the shared compositor client');
like($sway, qr/^swaybg_command -$/m,
	'Sway 1.12\'s own default swaybg is disabled (jawnos-wallpaper owns it)');
like($sway, qr/^include ~\/\.config\/sway\/config\.d\/\*$/m,
	'per-machine overrides come from ~/.config/sway/config.d');

done_testing();

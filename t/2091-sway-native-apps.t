# tests-for: desktop/jawnos_desktop/native_apps.py desktop/tests/test_native_apps.py desktop/applications/fuzzel.desktop desktop/install.sh desktop/jawnos_desktop/qt_shell.py desktop/jawnos_desktop/gtk_shell.py public/js/manager/manager/05_start_menu.js public/js/manager/manager/11_lock_session.js perl/help/topics_features.pl docs/desktop-wayland.md
# covers:    native applications in the JawnOS start menu: the XDG desktop-entry
#            catalogue (filtering, shelf categories, field-code expansion,
#            terminal launch), the desktop shell bridge actions (native_apps
#            and native_launch in Qt and GTK), and the page rows that fetch,
#            render and launch a catalogue id.

use strict;
use warnings;

use FindBin;
use lib "$FindBin::Bin/lib", "t/lib";
use Test::More;
use File::Slurp qw(read_file);
use JawnOSTest;

my $root = root();
my $python = $ENV{'PYTHON'} || 'python3';
my $module = read_file("$root/desktop/jawnos_desktop/native_apps.py");
my $qt = read_file("$root/desktop/jawnos_desktop/qt_shell.py");
my $gtk = read_file("$root/desktop/jawnos_desktop/gtk_shell.py");
my $menu = read_file("$root/public/js/manager/manager/05_start_menu.js");
my $lockjs = read_file("$root/public/js/manager/manager/11_lock_session.js");
my $help = read_file("$root/perl/help/topics_features.pl");
my $doc = read_file("$root/docs/desktop-wayland.md");
my $install = read_file("$root/desktop/install.sh");

{
	my $out = qx{cd "$root" && "$python" -m unittest discover -s desktop/tests -p 'test_native_apps.py' 2>&1};
	is($? >> 8, 0, 'the native-app unit tests pass');
	unlike($out, qr/FAILED|ERROR/, 'the native-app unit suite has no failures');
}

like($module, qr/^def scan\(app_dirs=None, sessions=SESSIONS\):/m,
	'the catalogue scans XDG application directories');
like($module, qr/^def parse_desktop\(path, desktop_id, sessions=SESSIONS\):/m,
	'one desktop entry is parsed for visibility and session rules');
like($module, qr/^def shelf_category\(categories\):/m,
	'freedesktop categories map to a JawnOS shelf');
like($module, qr/^def expand_exec\(exec_line, name="", icon="", path=""\):/m,
	'Exec field codes are expanded as argv');
like($module, qr/^def launch\(desktop_id, runner=None, foot=None, apps=None\):/m,
	'launch takes a catalogue id, not a command');
like($module, qr/if app is None:\s*\n\s*return \{"ok": False, "error": "unknown app"\}/,
	'an unknown id is refused');
like($module, qr/^def bundled_overrides_dir\(\):/m,
	'bundled desktop-entry overrides sit between the user and system dirs');
like($module, qr/^def icon_lookup_kind\(name, exists=None\):/m,
	'the shells share one icon lookup order');
ok(-f "$root/desktop/applications/fuzzel.desktop",
	'the fuzzel override desktop entry ships with the checkout');
like($install, qr/applications\/fuzzel\.desktop/, 'the installer installs the fuzzel override');
like($install, qr/\$APPS\/fuzzel\.desktop/, 'into the user applications directory');
unlike($module, qr/from PySide6|from gi\.repository|import tkinter/,
	'the catalogue module is toolkit-free');

like($qt, qr/"native_apps", "native_launch"/, 'the Qt bridge allows the native-app actions');
like($qt, qr/native_apps\.catalog\(_native_icon_data\)/,
	'the Qt bridge renders theme icons for the catalogue');
like($qt, qr/native_apps\.icon_lookup_kind\(name\)/,
	'using the shared icon lookup order');
like($qt, qr/native_apps\.launch\(str\(args\.get\("id"\) or ""\)\)/,
	'the Qt bridge launches a catalogue id');
like($gtk, qr/"native_apps", "native_launch"/, 'the GTK bridge allows the same actions');
like($gtk, qr/gi\.require_version\("GdkPixbuf", "2\.0"\)/,
	'the GTK shell loads the GdkPixbuf namespace');
like($gtk, qr/^def _native_icon_data\(name\):/m,
	'the GTK bridge renders theme icons for the catalogue');
like($gtk, qr/native_apps\.catalog\(_native_icon_data\)/,
	'through the shared icon loader');
like($gtk, qr/native_apps\.icon_lookup_kind\(name\)/,
	'using the shared icon lookup order');
like($gtk, qr/native_apps\.launch\(str\(args\.get\("id"\) or ""\)\)/,
	'and launches the same catalogue ids');

like($menu, qr/function startMenuNativeLoad\(\)/, 'the start menu loads native apps');
like($menu, qr/jawnosDesktopCall\('native_apps', \{\}, 10000\)/,
	'through the desktop bridge');
like($menu, qr/function startMenuNativeSync\(\)/, 'and syncs their rows');
like($menu, qr/data-native-id/, 'each native row carries its catalogue id');
like($menu, qr/jawnosDesktopCall\('native_launch', \{ id: id \}, 10000\)/,
	'a press launches it');
like($menu, qr/startMenuNativeLoad\(\);\s*\n\tstartMenuNativeSync\(\);/,
	'listifying the menu brings the native rows in');
like($lockjs, qr/function jawnosDesktopCall\(action, args, timeout_ms\)/,
	'the bridge call takes a timeout');
like($lockjs, qr/timeout_ms \|\| 2500/, 'defaulting to the old 2.5 s');
like($help, qr/Sway desktop the Apps catalogue also carries the machine\\'s native applications/,
	'the start-menu help topic names native apps');
like($doc, qr/Native apps in the start menu/, 'the desktop plan records the native app catalogue');

done_testing();

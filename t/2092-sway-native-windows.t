# tests-for: desktop/jawnos_desktop/native_windows.py desktop/tests/test_native_windows.py desktop/jawnos_desktop/qt_shell.py desktop/jawnos_desktop/gtk_shell.py desktop/jawnos_desktop/shell.py public/js/manager/taskbar/02_native_windows.js public/js/manager/taskbar.js public/js/manager/windows.js public/js/manager/keyboard.js public/js/manager/shell_layout.js public/js/manager/taskbar_edit/01_window_events.js public/js/manager/taskbar_edit.js desktop/wayland/sway.conf desktop/wayland/jawnos-session perl/help/topics_features.pl docs/desktop-wayland.md
# covers:    native Sway windows as JawnOS windows: the shared window list and
#            whitelisted actions (focus/close/fullscreen/floating), the desktop
#            bridge on both engines, the in-page taskbar and dock tiles with
#            their right-click menu, the shell bar's window menu, and the Sway
#            session's page-tiled/native-floating rule, flat pointer profile
#            and matching cursor theme.

use strict;
use warnings;

use FindBin;
use lib "$FindBin::Bin/lib", "t/lib";
use Test::More;
use File::Slurp qw(read_file);
use JawnOSTest;

my $root = root();
my $python = $ENV{'PYTHON'} || 'python3';
my $module = read_file("$root/desktop/jawnos_desktop/native_windows.py");
my $qt = read_file("$root/desktop/jawnos_desktop/qt_shell.py");
my $gtk = read_file("$root/desktop/jawnos_desktop/gtk_shell.py");
my $shell = read_file("$root/desktop/jawnos_desktop/shell.py");
my $js = read_file("$root/public/js/manager/taskbar/02_native_windows.js");
my $windows = read_file("$root/public/js/manager/windows.js");
my $keyboard = read_file("$root/public/js/manager/keyboard.js");
my $events = read_file("$root/public/js/manager/taskbar_edit/01_window_events.js");
my $edit = read_file("$root/public/js/manager/taskbar_edit.js");
my $taskbar = read_file("$root/public/js/manager/taskbar.js");
my $layout = read_file("$root/public/js/manager/shell_layout.js");
my $sway = read_file("$root/desktop/wayland/sway.conf");
my $session = read_file("$root/desktop/wayland/jawnos-session");
my $services = read_file("$root/desktop/wayland/jawnos-compositor-session-services");
my $bootstrap = read_file("$root/desktop/wayland/bootstrap.sh");
my $idle = read_file("$root/desktop/jawnos_desktop/idle.py");
my $help = read_file("$root/perl/help/topics_features.pl");
my $doc = read_file("$root/docs/desktop-wayland.md");

{
	my $out = qx{cd "$root" && "$python" -m unittest discover -s desktop/tests -p 'test_native_windows.py' 2>&1};
	is($? >> 8, 0, 'the native-window unit tests pass');
	unlike($out, qr/FAILED|ERROR/, 'the native-window unit suite has no failures');
}

like($module, qr/^def sway_windows\(tree, skip_apps=TASKBAR_SKIP_APPS\):/m,
	'the shared helper selects visible Sway windows');
like($module, qr/^PAGE_APPS = \("jawnos", "jawnos-desktop"\)/m,
	'the JawnOS page surface is not a window in its own taskbar');
like($module, qr/^def windows\(runner=None, skip_apps=TASKBAR_SKIP_APPS \+ PAGE_APPS\):/m,
	'the page-facing window list leaves the page out');
like($module, qr/^ACTIONS = \{/m, 'the actions are a whitelist');
like($module, qr/"minimize", "restore"/,
	'and the compositor adds minimize and restore');
like($module, qr/command = "minimize %d" % cid/,
	'sending the compositor minimize command');
like($module, qr/compositor_ipc\.request\("focus %d" % cid\)/,
	'focusing a restored window');
like($module, qr/"focus": "focus",\s*\n\s*"close": "kill",\s*\n\s*"fullscreen": "fullscreen toggle",\s*\n\s*"floating": "floating toggle"/,
	'focus, close, fullscreen and floating are the whole set');
unlike($module, qr/from PySide6|from gi\.repository/, 'the shared module imports no toolkit');

like($qt, qr/"sway_windows", "sway_window_action"/,
	'the Qt bridge allows the native-window actions');
like($qt, qr/native_windows\.windows\(\)/, 'the Qt bridge answers the window list');
like($qt, qr/native_windows\.action\(args\.get\("id"\),/, 'and runs a whitelisted action');
like($gtk, qr/"sway_windows", "sway_window_action"/,
	'the GTK bridge allows the same actions');
like($gtk, qr/native_windows\.action\(args\.get\("id"\),/,
	'and runs the same whitelisted action');

like($js, qr/jawnosDesktopCall\('sway_windows', \{\}, 4000\)/,
	'the page polls the desktop bridge for native windows');
like($js, qr/jawnosDesktopCall\('sway_window_action', \{ id: id, action: action \}, 5000\)/,
	'and acts on one through the bridge');
like($js, qr/function jawnosNativeTaskbarTiles\(\)/, 'the page builds native taskbar tiles');
like($js, qr/function jawnosNativeDockFaces\(\)/, 'and native dock faces');
like($js, qr/function jawnosNativeWindowMenu\(tile, x, y\)/,
	'right-click builds the native window menu');
like($js, qr/if \(win\.minimized === true\) \{\n\t\tcontext\.append\(row\('restore'/,
	'with a Restore row for a minimized compositor window');
like($js, qr/else if \(win\.minimized === false\) \{\n\t\tcontext\.append\(row\('minimize'/,
	'and a Minimize row for a shown one');
like($js, qr/function jawnosNativeWindowClick\(tile\)/,
	'a press focuses the native window');
like($windows, qr/jawnosNativeTaskbarTiles\(\)/, 'the taskbar includes the native tiles');
like($windows, qr/native_window_toggle/, 'a native tile wears its own marker');
like($windows, qr/if \(\$\(this\)\.hasClass\('native_window_toggle'\)\)/,
	'a native tile press is answered by the desktop bridge');
like($windows, qr/jawnosNativeWindowsStamp\(\)/, 'native windows are in the taskbar stamp');
like($keyboard, qr/jawnosNativeDockFaces\(\)/, 'the dock includes the native faces');
like($keyboard, qr/key\.indexOf\('native:'\) === 0/, 'a native dock face answers its tile');
like($events, qr/win\.hasClass\('native_window_toggle'\)/, 'right-click on a native tile opens its menu');
like($edit, qr/el\.hasClass\('native_window_toggle'\)/, 'the state pass marks the focused native tile');
like($taskbar, qr/02_native_windows\.js/, 'the taskbar index names its native-window part');
like($shell, qr/def _window_menu\(self, con_id, global_pos\):/,
	'the session bar window buttons have a right-click menu');
like($shell, qr/native_windows\.action\(con_id, name\)/,
	'and use the same whitelisted actions');

like($sway, qr/for_window \[app_id="\.\*"\] floating enable/,
	'native apps float over the JawnOS page');
like($sway, qr/for_window \[app_id="\^\(jawnos\|jawnos-desktop\)\$"\] floating disable, border none/,
	'and the page itself stays the one tiled window');
like($sway, qr/^no_focus \[app_id="\^\(jawnos-voice-widget\|jawnos-voice\)\$" title="\^Jawn\$"\]/m,
	'the floating Jawn widget cannot steal focus on a Wayland re-map (the Guide panel still can)');
like($sway, qr/input "type:pointer" \{/, 'the pointer input block exists');
like($sway, qr/accel_profile flat/, 'the mouse uses a flat profile');
like($sway, qr/seat seat0 xcursor_theme breeze-cursors-snow 31/,
	'the seat cursor matches the owner theme and size');
like($sway, qr/XCURSOR_THEME=breeze-cursors-snow XCURSOR_SIZE=31/,
	'the bar environment carries the same cursor');
like($session, qr/export XCURSOR_THEME=\$\{XCURSOR_THEME:-breeze-cursors-snow\}/,
	'the desktop session exports the cursor theme for native apps');
like($session, qr/export XCURSOR_SIZE=\$\{XCURSOR_SIZE:-31\}/,
	'and the cursor size');

like($help, qr/joins the JawnOS taskbar and dock like any other window/,
	'the help topic describes native windows as JawnOS windows');
like($doc, qr/Native windows as JawnOS windows/, 'the desktop plan records the native window slice');

# JawnOS desks are the workspaces; Sway keeps one internal workspace per desk.
like($module, qr/^def switch_desk\(desk_id, runner=None\):/m, 'the bridge switches a JawnOS desk');
like($module, qr/^DESK_PREFIX = "jawnos-"/m, 'with one internal Sway workspace per desk');
like($qt, qr/"sway_desk"/, 'the Qt bridge allows sway_desk');
like($qt, qr/native_windows\.switch_desk\(args\.get\("id"\)\)/, 'and calls the desk switch');
like($gtk, qr/"sway_desk"/, 'the GTK bridge allows sway_desk');
like($gtk, qr/native_windows\.switch_desk\(args\.get\("id"\)\)/, 'and calls the desk switch');
like($js, qr/function jawnosSwayDeskSync\(desk\)/, 'the page syncs the active desk to Sway');
like($js, qr/jawnosDesktopCall\('sway_desk', \{ id: id \}, 5000\)/, 'through the sway_desk bridge action');
like($js, qr/if \(desk && typeof desk === 'object' && desk\.kind === 'peer'\) \{ return; \}/,
	'a peer desk does not switch the local Sway workspace');
like($layout, qr/if \(typeof jawnosSwayDeskSync == 'function'\) \{ jawnosSwayDeskSync\(active\); \}/,
	'every shell layout apply keeps Sway on the active JawnOS desk');
like($shell, qr/self\.ws_box\.setVisible\(False\)/, 'the session bar no longer shows Sway workspaces');
like($doc, qr/JawnOS desks are the workspaces; Sway workspaces are internal per-desk/,
	'the desktop plan records JawnOS desks as the workspaces');
like($help, qr/JawnOS\\'s desks are the workspaces/, 'the help topic says the same');

# XDG autostart is not processed by Sway: no XFCE session/tray entry starts, and
# each XFCE service has a JawnOS replacement that the session actually starts.
my $sway_active = join("\n", grep { !/^\s*#/ } split /\n/, $sway);
my $session_active = join("\n", grep { !/^\s*#/ } split /\n/, $session);
my $services_active = join("\n", grep { !/^\s*#/ } split /\n/, $services);
for my $entry (qw(xfce4-session xfwm4 xfce4-panel xfdesktop xfsettingsd
		xfce4-power-manager xfce4-notifyd xfce4-screensaver xfce4-clipman
		nm-applet blueman-applet pamac-tray xcape)) {
	unlike($sway_active, qr/\b\Q$entry\E\b/, "the Sway config does not start $entry");
	unlike($session_active, qr/\b\Q$entry\E\b/, "jawnos-session does not start $entry");
	unlike($services_active, qr/\b\Q$entry\E\b/, "the compositor services do not start $entry");
}
unlike($sway_active . $session_active . $services_active,
	qr{(?:/etc/xdg/autostart|\.config/autostart|xdg-autostart)},
	'no session script reads XDG autostart entries');
like($sway_active, qr/jawnos-session/, 'the Sway session starts jawnos-session');
like($sway_active, qr/jawnos-wallpaper/, 'and jawnos-wallpaper (wallpaper)');
like($sway_active, qr/jawnos-shell/, 'and jawnos-shell (the bar with native notifications)');
like($sway_active, qr/jawnos-usage/, 'and jawnos-usage (app time)');
like($sway_active, qr/jawnos-idle/, 'and jawnos-idle (idle lock/swaylock policy)');
unlike($sway, qr/^# exec --no-startup-id swayidle/m,
	'the stale commented swayidle block is gone');
like($sway_active, qr/jawnos-display --once/, 'and jawnos-display (display modes)');
like($sway_active, qr/wl-copy/, 'the print binding uses wl-clipboard');
like($session_active, qr/jawnos-audio/, 'jawnos-session starts the audio server (sound replacement)');
like($session_active, qr/jawnosctl/, 'and the JawnOS server');
like($idle, qr/swaylock/, 'the idle policy locks with swaylock on Sway');
like($shell, qr/class ToastWindow/, 'jawnos-shell is the native notification surface');
for my $app (qw(network sound power)) {
	ok(-f "$root/templates/apps/$app.html.ep", "the JawnOS " . ucfirst($app) . " app replaces its XFCE service");
}
like($bootstrap, qr/wl-clipboard/, 'bootstrap installs wl-clipboard for the clipboard replacement');
like($doc, qr/network .*JawnOS Network\s+app/s, 'the desktop plan maps network to the JawnOS Network app');
like($doc, qr/sound .*JawnOS Sound/, 'and sound to the JawnOS Sound app');
like($doc, qr/power\/battery .*JawnOS Power/, 'and power to the JawnOS Power app');
like($doc, qr/notifications .*JawnOS native notifications/, 'and notifications to the native surface');
like($doc, qr/display modes .*jawnos-display/, 'and display modes to jawnos-display');

done_testing();

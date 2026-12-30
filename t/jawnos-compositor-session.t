# tests-for: desktop/wayland/jawnos-compositor-session desktop/wayland/jawnos-compositor-session-services desktop/wayland/jawnos-compositor.desktop.in desktop/wayland/jawnos-session desktop/wayland/jawnos-session-select desktop/wayland/bootstrap.sh desktop/install.sh desktop/wayland/jawnos-portals.conf desktop/mkosi/mkosi.extra/usr/share/xdg-desktop-portal/jawnos-portals.conf
# covers:    the JawnOS compositor session wrapper, its startup services script
#            and the LightDM/Wayland session entry template: the compositor is
#            launched with --startup running the existing session services
#            without Sway, and the entry template installs a selectable session.

use strict;
use warnings;

use File::Temp qw(tempdir);
use FindBin;
use Test::More;
use File::Slurp qw(read_file);

my $root = "$FindBin::Bin/..";
my $wayland = "$root/desktop/wayland";
my $session = "$wayland/jawnos-compositor-session";
my $services = "$wayland/jawnos-compositor-session-services";
my $entry = "$wayland/jawnos-compositor.desktop.in";
my $existing = "$wayland/jawnos-session";
my $portals = "$wayland/jawnos-portals.conf";
my $mkosi_portals = "$root/desktop/mkosi/mkosi.extra/usr/share/xdg-desktop-portal/jawnos-portals.conf";
my $select = "$wayland/jawnos-session-select";
my $bootstrap = "$wayland/bootstrap.sh";

my $session_src = read_file($session);
my $services_src = read_file($services);
my $entry_src = read_file($entry);
my $existing_src = read_file($existing);
my $portals_src = read_file($portals);
my $mkosi_portals_src = read_file($mkosi_portals);

ok(-f $session, 'the compositor session wrapper exists');
ok(-x $session, 'the compositor session wrapper is executable');
ok(-f $services, 'the startup services script exists');
ok(-x $services, 'the startup services script is executable');
ok(-f $entry, 'the session entry template exists');

for my $pair ([$session, 'compositor session wrapper'],
		[$services, 'compositor services script']) {
	my ($path, $label) = @$pair;
	my $out = `sh -n '$path' 2>&1`;
	is($? >> 8, 0, "$label passes sh -n") or diag($out);
}

like($session_src, qr/^set -eu$/m, 'the session wrapper is strict POSIX sh');
like($session_src, qr/XCURSOR_THEME=\$\{XCURSOR_THEME:-breeze-cursors-snow\}/,
	'it exports the house cursor theme');
like($session_src, qr/XCURSOR_SIZE=\$\{XCURSOR_SIZE:-31\}/,
	'and cursor size');
like($session_src, qr/XDG_CURRENT_DESKTOP=\$\{XDG_CURRENT_DESKTOP:-jawnos\}/,
	'and the JawnOS desktop name');
like($session_src, qr/XDG_SESSION_TYPE=wayland/, 'and the Wayland session type');
like($session_src, qr/JAWNOS_COMPOSITOR_SOCKET=.*jawnos-compositor\.sock/,
	'it exports one compositor socket path for the session');
like($session_src, qr/export JAWNOS_COMPOSITOR_SOCKET/, 'and exports it to the services');
like($session_src, qr/desktop\/compositor\/build\.sh/, 'it builds the compositor when missing');
like($session_src, qr/build\.sh" --if-stale/, 'and rebuilds a stale compositor on session start');
like($session_src, qr/desktop\/compositor\/build-lock\.sh/, 'and the padlock lock surface');
like($session_src, qr/build-lock\.sh" --if-stale/, 'rebuilding that too when its source moved');
like($session_src, qr/LOCK_UI=/, 'naming the lock UI binary');
like($session_src, qr/--startup/, 'and starts the compositor with the services script');

my $dry = `JAWNOS_COMPOSITOR_SESSION_DRY_RUN=1 sh '$session' 2>&1`;
is($? >> 8, 0, 'the session wrapper supports dry-run') or diag($dry);
like($dry, qr/desktop\/compositor\/build\/jawnos-compositor/,
	'the dry-run names the compositor binary');
like($dry, qr/--startup/, 'the dry-run includes --startup');
like($dry, qr/^socket: .*jawnos-compositor.*\.sock$/m,
	'and names the exported compositor socket');
like($dry, qr/jawnos-compositor-session-services/,
	'and points --startup at the services script');
like($dry, qr/build-lock:.*jawnos-lock-ui/,
	'and the dry-run names the lock surface build');
my $dry_arg = `sh '$session' --dry-run 2>&1`;
is($? >> 8, 0, '--dry-run is accepted as an argument') or diag($dry_arg);
like($dry_arg, qr/--startup/, 'and prints the same command');

like($services_src, qr/^set -eu$/m, 'the services script is strict POSIX sh');
like($services_src, qr/SESSION_PID=\$!/, 'it tracks the desktop session pid');
like($services_src, qr/wait "\$SESSION_PID"/, 'and waits for it to exit');
like($services_src, qr/while :; do/, 'it supervises the desktop session instead of ending at the first view exit');
like($services_src, qr/JAWNOS_SESSION_RESTART_DELAY/, 'with a configurable restart delay');
like($services_src, qr/desktop session exited; restarting/, 'and logs each respawn');
like($services_src, qr/run_bg .*jawnos-session/, 'respawning the same session script');
like($services_src, qr/trap 'finish; exit 0' TERM INT HUP/,
	'cleaning up and exiting on compositor termination');
like($services_src, qr/\[ "\$rc" -ne 3 \] && return 0/,
	'retrying jawnos-usage when the old session still holds the lock');
like($services_src, qr/WAYLAND_DISPLAY XDG_CURRENT_DESKTOP XDG_SESSION_TYPE/,
	'exporting the session type to systemd --user');
like($services_src, qr/XDG_RUNTIME_DIR JAWNOS_COMPOSITOR_SOCKET/,
	'along with the compositor socket path');
like($services_src, qr/jawnos-session/, 'it starts the existing session script');
like($services_src, qr/jawnos-wallpaper/, 'and the wallpaper helper');
like($services_src, qr/jawnos-shell/, 'and the session bar');
like($services_src, qr/jawnos-usage/, 'and the app-time watcher');
like($services_src, qr/jawnos-idle/, 'and the idle helper');
like($services_src, qr/polkit-gnome-authentication-agent-1/,
	'and the polkit agent');
unlike($services_src, qr/\bsway\b/i, 'it does not depend on Sway');
like($services_src, qr/dbus-update-activation-environment/,
	'it exports WAYLAND_DISPLAY to systemd --user');
like($services_src, qr/systemctl --user import-environment/,
	'through both activation and user manager paths');

my $sdry = `JAWNOS_COMPOSITOR_SESSION_DRY_RUN=1 sh '$services' 2>&1`;
is($? >> 8, 0, 'the services script supports dry-run') or diag($sdry);
for my $name (qw(jawnos-session jawnos-wallpaper jawnos-shell jawnos-usage jawnos-idle)) {
	like($sdry, qr/\Q$name\E/, "the services dry-run names $name");
}
like($sdry, qr/polkit-gnome/, 'the services dry-run names the polkit agent');
like($services_src, qr/^DISPLAY_BIN=\$\(command -v jawnos-display 2>\/dev\/null \|\| true\)$/m,
	'it finds jawnos-display on PATH');
like($services_src, qr/desktop\/mkosi\/mkosi\.extra\/usr\/local\/bin\/jawnos-display/,
	'falling back to the checkout copy');
like($services_src, qr/run_bg "\$DISPLAY_BIN" --once/,
	'and runs the display pass in the background');
unlike($services_src, qr/if \[ -x \/usr\/local\/bin\/jawnos-display \]/,
	'without the hardcoded /usr/local/bin check');
like($sdry, qr/jawnos-display --once/, 'the services dry-run names jawnos-display');

# --- native coordinator bar (opt-in, B1 launch seam) -----------------------
like($services_src, qr/JAWNOS_NATIVE_COORDINATOR/, 'the native coordinator bar is opt-in by flag');
like($services_src, qr{perl/ui/jawn-ui-coordinator}, 'it launches the staged coordinator host');
like($services_src, qr/engine_coordinator_bridge\.pl/, 'over the coordinator line bridge');
unlike($sdry, qr/jawn-ui-coordinator/, 'the coordinator bar is off in the default services dry-run');
my $cdry = `JAWNOS_COMPOSITOR_SESSION_DRY_RUN=1 JAWNOS_NATIVE_COORDINATOR=1 sh '$services' 2>&1`;
is($? >> 8, 0, 'the services dry-run with the coordinator flag is ok') or diag($cdry);
like($cdry, qr/jawn-ui-coordinator/, 'the flagged dry-run names the coordinator host');
like($cdry, qr/engine_coordinator_bridge\.pl/, 'and the bridge command');
like($services_src, qr/^export JAWNOS_ROOT$/m, 'the services export JAWNOS_ROOT for the installed desktop app');
like($session_src, qr/^export JAWNOS_ROOT$/m, 'and the session wrapper exports it too');

like($entry_src, qr/^\[Desktop Entry\]$/m, 'the session entry has a Desktop Entry');
like($entry_src, qr/^Name=JawnOS Compositor$/m, 'with the compositor name');
like($entry_src, qr/^Exec=\@SESSION\@$/m, 'and a configurable Exec placeholder');
like($entry_src, qr/^Type=Application$/m, 'and the application type');
like($entry_src, qr/^DesktopNames=jawnos$/m, 'and the JawnOS desktop name');

like($existing_src, qr/--webview/, 'the existing session script is still the desktop launcher');
like($existing_src, qr/status --json 2>\/dev\/null \| grep -q '"jawn_up": true'/,
	'the session waits for the Manager health JSON, not the BLE running line');
unlike($existing_src, qr/status 2>\/dev\/null \| grep -q 'running'/,
	'a bare running match no longer skips the wait');

ok(-f $portals, 'the JawnOS portal preference file exists');
ok(-f $mkosi_portals, 'and the mkosi image ships it');
is($portals_src, $mkosi_portals_src,
	'the table and image copies of jawnos-portals.conf agree');
like($portals_src, qr/^\[preferred\]$/m, 'the portal preference has a preferred section');
like($portals_src, qr/^default=gtk$/m, 'defaulting to the gtk portal');
like($portals_src, qr/^org\.freedesktop\.impl\.portal\.ScreenCast=wlr$/m,
	'routing ScreenCast to xdg-desktop-portal-wlr');
like($portals_src, qr/^org\.freedesktop\.impl\.portal\.Screenshot=wlr$/m,
	'and Screenshot to xdg-desktop-portal-wlr');
like($portals_src, qr/^org\.freedesktop\.impl\.portal\.Inhibit=none$/m,
	'and leaving Inhibit to Wayland idle-inhibit');

# --- session selector helper -------------------------------------------------
ok(-f $select, 'the session selector helper exists');
ok(-x $select, 'the session selector helper is executable');
my $sel_check = `python3 -m py_compile '$select' 2>&1`;
is($? >> 8, 0, 'the session selector compiles') or diag($sel_check);
my $sel_src = read_file($select);
like($sel_src, qr{/etc/lightdm/lightdm\.conf}, 'it edits lightdm.conf');
like($sel_src, qr{/var/lib/AccountsService/users/}, 'the AccountsService user file');
like($sel_src, qr{XSession}, 'with XSession');
like($sel_src, qr{\.dmrc}, 'and ~/.dmrc');
like($sel_src, qr{accounts-daemon}, 'refreshing the AccountsService cache');
like($sel_src, qr{"restart",\s*"--no-block",\s*"lightdm"}, 'and restarting LightDM');
like($sel_src, qr{/usr/share/wayland-sessions}, 'it verifies the target Wayland session desktop entry');
like($sel_src, qr{/usr/share/xsessions}, 'and the X11 session desktop entry');
like($sel_src, qr{--force}, 'with a force override');
my $boot_src = read_file($bootstrap);
like($boot_src, qr{jawnos-session-select}, 'bootstrap installs the session selector');
my $install_src = read_file("$root/desktop/install.sh");
like($install_src, qr{jawnos-session-select}, 'and install.sh links the session selector into ~/.local/bin');

my $sel_tmp = tempdir(CLEANUP => 1);
my $ldm = "$sel_tmp/lightdm.conf";
my $acc = "$sel_tmp/users/jawn";
my $dmrc_f = "$sel_tmp/.dmrc";
my $dropin = "$sel_tmp/60-jawnos-test.conf";
mkdir "$sel_tmp/users";
for my $pair ([$ldm, "[Seat:*]\nuser-session=xfce\n"],
		[$dropin, "[Seat:*]\nuser-session=xfce\n"],
		[$acc, "[User]\nXSession=xfce\n"],
		[$dmrc_f, "[Desktop]\nSession=xfce\n"]) {
	open(my $fh, '>', $pair->[0]) or die "$pair->[0]: $!";
	print {$fh} $pair->[1];
	close $fh;
}
my $sel_sessions = "$sel_tmp/sessions";
my $sel_xsessions = "$sel_tmp/xsessions";
mkdir $sel_sessions;
mkdir $sel_xsessions;
my $sel_args = "--lightdm-conf '$ldm' --dropin '$dropin' --accounts-file '$acc' --dmrc '$dmrc_f' --no-restart --sessions-dir '$sel_sessions' --xsessions-dir '$sel_xsessions'";
for my $id (qw(jawnos-compositor jawnos)) {
	open(my $fh, '>', "$sel_sessions/$id.desktop") or die "$sel_sessions/$id.desktop: $!";
	print {$fh} "[Desktop Entry]\nName=$id\nExec=true\nType=Application\n";
	close $fh;
}
# XFCE is an X11 session: its entry lives in xsessions, not wayland-sessions.
open(my $xfce_fh, '>', "$sel_xsessions/xfce.desktop") or die "$sel_xsessions/xfce.desktop: $!";
print {$xfce_fh} "[Desktop Entry]\nName=xfce\nExec=true\nType=Application\n";
close $xfce_fh;
my $s1 = `python3 '$select' jawnos-compositor $sel_args 2>&1`;
is($? >> 8, 0, 'the selector switches to jawnos-compositor') or diag($s1);
like(read_file($ldm), qr/^user-session=jawnos-compositor$/m, 'lightdm.conf names the compositor session');
like(read_file($dropin), qr/^user-session=jawnos-compositor$/m, 'the drop-in stays in step');
like(read_file($acc), qr/^XSession=jawnos-compositor$/m, 'AccountsService names the compositor session');
like(read_file($dmrc_f), qr/^Session=jawnos-compositor$/m, '~/.dmrc names the compositor session');
my $s2 = `python3 '$select' sway $sel_args 2>&1`;
is($? >> 8, 0, 'the selector switches to Sway') or diag($s2);
like(read_file($ldm), qr/^user-session=jawnos$/m, 'lightdm.conf names the Sway entry');
like(read_file($acc), qr/^XSession=jawnos$/m, 'AccountsService names the Sway entry');
like(read_file($dmrc_f), qr/^Session=jawnos$/m, '~/.dmrc names the Sway entry');
my $s3 = `python3 '$select' xfce $sel_args 2>&1`;
is($? >> 8, 0, 'the selector switches to XFCE') or diag($s3);
like(read_file($ldm), qr/^user-session=xfce$/m, 'lightdm.conf names XFCE');
like(read_file($acc), qr/^XSession=xfce$/m, 'AccountsService names XFCE');
like(read_file($dmrc_f), qr/^Session=xfce$/m, '~/.dmrc names XFCE');
my $s4 = `python3 '$select' nonsense $sel_args 2>&1`;
isnt($? >> 8, 0, 'an unknown session is refused');
my $s5 = `python3 '$select' jawnos-compositor --dry-run --no-restart --lightdm-conf '$ldm' --dropin '$dropin' --accounts-file '$acc' --dmrc '$dmrc_f' --sessions-dir '$sel_sessions' --xsessions-dir '$sel_xsessions' 2>&1`;
is($? >> 8, 0, 'a dry run succeeds') or diag($s5);
like(read_file($ldm), qr/^user-session=xfce$/m, 'a dry run leaves lightdm.conf alone');
my $s6 = `python3 '$select' jawnos-compositor --lightdm-conf '$ldm' --dropin '$dropin' --accounts-file '$acc' --dmrc '$dmrc_f' --no-restart --sessions-dir '$sel_tmp/empty' --xsessions-dir '$sel_tmp/empty' 2>&1`;
isnt($? >> 8, 0, 'a missing session desktop entry is refused');
like(read_file($ldm), qr/^user-session=xfce$/m, 'and nothing is written when it is missing');
my $s7 = `python3 '$select' jawnos-compositor --lightdm-conf '$ldm' --dropin '$dropin' --accounts-file '$acc' --dmrc '$dmrc_f' --no-restart --sessions-dir '$sel_tmp/empty' --xsessions-dir '$sel_tmp/empty' --force 2>&1`;
is($? >> 8, 0, '--force switches even without the session entry') or diag($s7);
like(read_file($ldm), qr/^user-session=jawnos-compositor$/m, 'and writes the forced selection');

done_testing();

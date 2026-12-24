# tests-for: desktop/compositor/lock_ui.c desktop/compositor/build-lock.sh desktop/compositor/ext-session-lock-v1.xml desktop/jawnos-lock desktop/jawnos-compositor-ctl desktop/jawnos_desktop/lock.py desktop/jawnos_desktop/compositor_ctl.py desktop/tests/test_lock.py desktop/compositor/main.c desktop/compositor/ipc.c desktop/jawnos_desktop/compositor_ipc.py desktop/jawnos_desktop/idle.py desktop/jawnos_desktop/core.py lib/JawnOS/Controller/manager_misc4.pm
# covers:    the JawnOS padlock session lock: ext-session-lock-v1 support in
#            the compositor, the lock surface client that draws the padlock
#            screen, the Python driver that asks a paired device for a
#            fingerprint and unlocks when the house opens, and the
#            compositor control used by jawnos-idle.

use strict;
use warnings;

use File::Temp qw(tempdir);
use FindBin;
use lib "$FindBin::Bin/lib", "t/lib";
use Test::More;
use File::Slurp qw(read_file);

my $root = "$FindBin::Bin/..";
my $dir = "$root/desktop/compositor";
my $python = $ENV{'PYTHON'} || 'python3';
my $ui_c = read_file("$dir/lock_ui.c");
my $build_lock = read_file("$dir/build-lock.sh");
my $xml = read_file("$dir/ext-session-lock-v1.xml");
my $lock_py = read_file("$root/desktop/jawnos_desktop/lock.py");
my $ctl_py = read_file("$root/desktop/jawnos_desktop/compositor_ctl.py");
my $entry = read_file("$root/desktop/jawnos-lock");
my $ctl_entry = read_file("$root/desktop/jawnos-compositor-ctl");
my $main_c = read_file("$dir/main.c");
my $ipc_c = read_file("$dir/ipc.c");
my $ipc_py = read_file("$root/desktop/jawnos_desktop/compositor_ipc.py");
my $idle = read_file("$root/desktop/jawnos_desktop/idle.py");

subtest 'Python lock and compositor-ctl tests pass' => sub {
	my $out = qx{cd "$root" && "$python" -m unittest discover -s desktop/tests -p 'test_lock.py' 2>&1};
	is($? >> 8, 0, 'test_lock.py passes') or diag($out);
	unlike($out, qr/FAILED|ERROR/, 'the lock unit tests have no failures');
};

like($xml, qr/<protocol name="ext_session_lock_v1">/,
	'the vendored ext-session-lock-v1 XML is present');
like($ui_c, qr/#include "ext-session-lock-v1-client-protocol\.h"/,
	'the lock surface uses the generated session-lock client protocol');
like($ui_c, qr/ext_session_lock_manager_v1_lock\(/,
	'it takes an ext-session-lock-v1 lock');
like($ui_c, qr/ext_session_lock_v1_get_lock_surface\(/,
	'and creates a lock surface for each output');
like($ui_c, qr/ext_session_lock_surface_v1_ack_configure\(/,
	'and acknowledges the configured size');
like($ui_c, qr/ext_session_lock_v1_unlock_and_destroy\(/,
	'and unlocks through unlock_and_destroy');
like($ui_c, qr/ext_session_lock_v1_add_listener\(/, 'it listens for locked/finished');
like($ui_c, qr/uint32_t global_name;/, 'it tracks each output global name');
like($ui_c, qr/^static void remove_lock_output\(/m,
	'removing a lock surface when its output goes away');
like($ui_c, qr/out->global_name == name/, 'from the registry global_remove handler');
like($ui_c, qr/wl_output_destroy\(out->wl_output\)/, 'destroying the removed wl_output');
like($ui_c, qr/remove_lock_output\(&ui, out\)/, 'and cleaning outputs at exit');
like($ui_c, qr/rounded_rect\(/, 'it draws the padlock frame');
like($ui_c, qr/The house is locked\./, 'with the house-locked heading');
like($ui_c, qr/status /, 'and accepts status updates on stdin');
like($ui_c, qr/emit_line\("ask"\)/, 'Enter/Space or a click asks again');
like($ui_c, qr/emit_line\("locked"\)/, 'and reports the locked event');

like($build_lock, qr/wayland-client/, 'build-lock.sh checks wayland-client');
like($build_lock, qr/--if-stale/, 'build-lock.sh supports --if-stale for a pull restage');
like($build_lock, qr/echo "built: /, 'and prints the built line the git watcher logs');
like($build_lock, qr/\bcairo\b/, 'and cairo');
like($build_lock, qr/wayland-scanner client-header/, 'it generates the client header');
like($build_lock, qr/wayland-scanner private-code/, 'and the protocol code');
like($build_lock, qr/lock_ui\.c/, 'and compiles lock_ui.c');

like($main_c, qr/#include <wlr\/types\/wlr_session_lock_v1\.h>/,
	'the compositor includes wlroots session-lock support');
like($main_c, qr/wlr_session_lock_manager_v1_create\(/,
	'and exposes ext-session-lock-v1');
like($main_c, qr/static void server_new_session_lock\(/,
	'handling a new lock request');
like($main_c, qr/wlr_session_lock_v1_send_locked\(/,
	'and sending the locked event');
like($main_c, qr/wlr_session_lock_surface_v1_configure\(/,
	'configuring lock surfaces');
like($main_c, qr/struct jw_session_lock/, 'and tracking the active lock');
like($main_c, qr/static void session_lock_unlock\(/, 'and handling unlock');
like($main_c, qr/static void set_content_visible\(/, 'hiding the content while locked');
like($main_c, qr/set_content_visible\(server, false\)/, 'and restoring it after unlock');
like($main_c, qr/session is locked/, 'and refusing capture while locked');
like($main_c, qr/static void lock_update_backdrop\(/, 'and blanking all outputs');
like($main_c, qr/static bool ipc_dpms_cb\(/, 'and handling the dpms command');
like($main_c, qr/static bool ipc_screenshot_cb\(/, 'and a whole-output screenshot');

like($lock_py, qr/^UI_NAME = "jawnos-lock-ui"$/m, 'the lock driver names its surface');
like($lock_py, qr/^def lock_session\(/m, 'it locks through the manager');
like($lock_py, qr/^def ask_for_unlock\(/m, 'asks paired devices for a fingerprint');
like($lock_py, qr/padlock_phone_show/, 'through the phone prompt route');
like($lock_py, qr/^def padlock_state\(/m, 'and polls the padlock state');
like($lock_py, qr/^def is_unlocked\(/m, 'deciding when the house is open');
like($lock_py, qr/^class LockDriver:/m, 'with a driver owning the lock surface');
like($lock_py, qr/cmd.*unlock|send\("unlock"\)|send\(.*unlock/s,
	'and sending unlock when the state opens');
like($lock_py, qr/^def ensure_ui\(/m, 'building the lock surface when missing');
like($lock_py, qr/^    def _relaunch\(self\):/m,
	'restarting a lock surface that exits before the session is unlocked');
like($lock_py, qr/max_relaunches/, 'with a bounded relaunch limit');
like($lock_py, qr/^    def _start_ui\(self\):/m,
	'and a fresh surface and reader queue for each replacement');
like($entry, qr/from jawnos_desktop\.lock import main/,
	'jawnos-lock is the desktop entry point');

# The whole-house lock relays to peers, which can wait on an unreachable peer
# for its own timeout; that relay must not hold up the lock reply.
my $lock_ctl = read_file("$root/lib/JawnOS/Controller/manager_misc4.pm");
my ($lock_route) = $lock_ctl =~ /(sub action_12848 \{.*?\n\})/s;
ok($lock_route, 'the lock_session route can be read out of the controller');
like($lock_route, qr/if \(\$scope eq 'all'\) \{\s*&subs::subprocessor\(sub \{\s*Mojo::IOLoop->reset;\s*eval \{ &remote_relay_request\(\$c\); \};\s*\}, \{ name => 'lock session relay' \}\);/s,
	'the scope-all peer relay runs in a background subprocessor');
my $relay = index($lock_route, 'remote_relay_request($c)');
my $render = index($lock_route, 'render(json => { ok => 1');
ok($relay >= 0 && $render >= 0 && $relay < $render,
	'and the route renders the lock overlay without waiting on the relay');
like($lock_route, qr/render_to_string\(\s*template => 'locked_screen'[^;]*scripts => 1/s,
	'the lock reply renders the locked screen with its scripts');

like($ctl_py, qr/^def dpms\(/m, 'the compositor control exposes dpms');
like($ctl_py, qr/compositor_ipc\.dpms/, 'through the shared compositor client');
like($ctl_entry, qr/from jawnos_desktop\.compositor_ctl import main/,
	'jawnos-compositor-ctl is the desktop entry point');
like($ipc_py, qr/^def dpms\(/m, 'compositor_ipc sends dpms');
like($ipc_py, qr/^def screenshot\(/m, 'and screenshots');
like($idle, qr/jawnos-lock/, 'jawnos-idle knows the padlock lock screen');
like($idle, qr/jawnos-compositor-ctl/, 'and the compositor DPMS control');

SKIP: {
	my $deps = system('pkg-config --exists wayland-client cairo 2>/dev/null') == 0
		&& system('command -v wayland-scanner >/dev/null 2>&1') == 0;
	skip 'wayland-client/cairo development packages not installed', 2 unless $deps;
	my $tmp = tempdir(CLEANUP => 1);
	my $out = `cd "$root" && sh desktop/compositor/build-lock.sh "$tmp/jawnos-lock-ui" 2>&1`;
	is($? >> 8, 0, 'build-lock.sh compiles the lock surface') or diag($out);
	ok(-x "$tmp/jawnos-lock-ui", 'and produces the executable');
}

done_testing();

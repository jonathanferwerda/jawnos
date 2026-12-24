# tests-for: desktop/jawnos_desktop/shell.py desktop/jawnos_desktop/native_windows.py desktop/tests/test_shell_windows.py docs/desktop-wayland.md
# covers:    the Sway session bar lists the visible Sway windows as taskbar
#            buttons (pure selection helper, Qt buttons with focused state and
#            click-to-focus through swaymsg); the bar itself, the floating
#            voice widget, scratchpad and hidden windows stay out.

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
my $native = read_file("$root/desktop/jawnos_desktop/native_windows.py");
my $doc = read_file("$root/docs/desktop-wayland.md");

{
	my $out = qx{cd "$root" && "$python" -m unittest discover -s desktop/tests -p 'test_shell_windows.py' 2>&1};
	is($? >> 8, 0, 'the window-list unit tests pass');
	unlike($out, qr/FAILED|ERROR/, 'the window-list unit suite has no failures');
}

like($native, qr/^TASKBAR_SKIP_APPS = \("jawnos-session", "jawnos-voice-widget"\)/m,
	'the bar and floating voice widget are skipped');
like($native, qr/^def sway_windows\(tree, skip_apps=TASKBAR_SKIP_APPS\):/m,
	'a pure helper selects visible Sway windows');
like($src, qr/from \.native_windows import TASKBAR_SKIP_APPS, sway_windows/,
	'the bar shares the helper with the desktop bridge');
like($src, qr/windows = Signal\(object\)/, 'the worker hands the window list to the GUI');
like($src, qr/self\.signals\.windows\.connect\(self\.apply_windows\)/,
	'the bar renders the window list');
like($src, qr/def apply_windows\(self, windows\):/, 'the bar builds a button per window');
like($src, qr/button\.setProperty\("win", True\)/, 'each button wears the window-list property');
like($src, qr/button\.setProperty\("active", bool\(win\.get\("focused"\)\)\)/,
	'and marks the focused window');
like($src, qr/native_windows\.action\(con_id, "focus"\)/,
	'pressing a button focuses the window through the shared action');
like($native, qr/\[con_id=%d\] %s/, 'which builds the Sway criteria command');
like($src, qr/^def bar_windows\(rows, skip_apps=TASKBAR_SKIP_APPS\):/m,
	'and shapes compositor window rows for the session bar');
like($src, qr/^    def _refresh_compositor\(self\):/m,
	'with a compositor refresh path');
like($src, qr/compositor_ipc\.windows\(\)/,
	'listing native windows from the compositor IPC');
like($src, qr/usage\.focused_detail_from_compositor\(\)/,
	'and the focused app from the compositor too');
like($src, qr/if compositor_ipc\.available\(\):/,
	'preferring the compositor over Sway');
like($src, qr/self\.signals\.windows, windows\)/,
	'the Sway refresh emits the visible windows');
like($src, qr/def _window_menu\(self, con_id, global_pos\):/,
	'right-click on a window tile opens the same window menu');
like($doc, qr/jawnos-shell.*window list/s,
	'the desktop plan records the bar window list');

done_testing();

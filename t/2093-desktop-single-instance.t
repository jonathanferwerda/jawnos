# tests-for: desktop/jawnos_desktop/single_instance.py desktop/jawnos_desktop/qt_shell.py desktop/jawnos_desktop/gtk_panel.py desktop/jawnos-desktop desktop/tests/test_desktop_single_instance.py
# covers:    one jawnos-desktop window per user: the launcher asks a running
#            window to focus itself over the user-only control socket and
#            exits, both shells claim that socket before their window exists
#            and serve it from their GUI timer, --probe / --call stay one-off
#            windows, and a stale socket file is replaced
use strict;
use warnings;

use FindBin;
use Test::More;
use File::Slurp qw(read_file);

my $root = "$FindBin::Bin/..";
my $single = read_file("$root/desktop/jawnos_desktop/single_instance.py");
my $qt = read_file("$root/desktop/jawnos_desktop/qt_shell.py");
my $gtk_panel = read_file("$root/desktop/jawnos_desktop/gtk_panel.py");
my $entry = read_file("$root/desktop/jawnos-desktop");
my $suite = "$root/desktop/tests/test_desktop_single_instance.py";

plan skip_all => 'the desktop single-instance module is not in this tree'
	unless -f $suite;

like($single, qr/CONTROL_SOCKET_NAME = "desktop-control\.sock"/,
	'the control socket is named desktop-control.sock under the state dir');
like($single, qr/os\.chmod\(path, 0o600\)/, 'and is user-only (0600)');
like($single, qr/def should_forward/,
	'a launch asks should_forward whether it may hand over to a running window');
like($single, qr/"--probe", "--call"/,
	'--probe and the --call sidecar are one-off windows that never forward');
like($single, qr/cmd not in \("focus", "ping"\)/,
	'the socket takes only focus and ping - no page can drive the window');
like($single, qr/def pump\(self\)/,
	'focus requests marshal onto the GUI thread through pump()');

like($entry, qr/single_instance\.should_forward\(args\)/,
	'the launcher checks for a running window before either engine starts');
like($entry, qr/single_instance\.forward_focus\(\)/,
	'and a running window is asked to focus itself, then this launch exits');

like($qt, qr/control_listen\(control_path\)/,
	'the Qt shell claims the control socket before its window exists');
like($qt, qr/not args\.probe and not args\.call/,
	'except for the --probe and --call one-off windows');
like($qt, qr/FocusServer\.start_listener\(/,
	'the Qt shell serves focus once its window is showing');
like($qt, qr/control_timer\.timeout\.connect\(control_server\.pump\)/,
	'from the Qt timer, on the GUI thread');
like($qt, qr/show_window\(\)\s*\n\s*return True/,
	'and a focus request raises the Manager window (show_window)');

like($gtk_panel, qr/control_listen\(control_path\)/,
	'the GTK panel claims the control socket before its dashboard exists');
like($gtk_panel, qr/FocusServer\.start_listener\(/,
	'the GTK panel serves focus once its window is showing');
like($gtk_panel, qr/GLib\.timeout_add\(25, control_server\.pump\)/,
	'from the GTK main loop, on the GUI thread');
like($gtk_panel, qr/window\.present_window\(\)\s*\n\s*return True/,
	'and a focus request presents the dashboard window');

my $python = `command -v python3 2>/dev/null`;
chomp $python;
plan skip_all => 'python3 is not installed' unless length $python;

my $output = qx{cd "$root" && "$python" -m unittest discover -s desktop/tests -p 'test_desktop_single_instance.py' 2>&1};
my $status = $? >> 8;
is($status, 0, 'the desktop single-instance socket tests pass')
	or diag($output);

done_testing();

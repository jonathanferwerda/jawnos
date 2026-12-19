# tests-for: desktop/jawnos_desktop/voice.py desktop/jawnos_desktop/cli.py desktop/jawnos_desktop/usage.py desktop/jawnos_desktop/widget.py desktop/jawnos_desktop/placement.py desktop/jawnos_desktop/desktop_obstacles.py desktop/jawnos_desktop/companion.py desktop/jawnos_desktop/voice_service.py desktop/jawnos_desktop/session.py desktop/jawnos_desktop/qt_shell.py desktop/jawnos_desktop/gtk_panel.py desktop/wakeword/main.cpp desktop/wakeword/build.sh desktop/install.sh desktop/tests/test_circle_shape.py desktop/tests/test_desktop_obstacles.py desktop/tests/test_placement.py
# covers:    the desktop wake-word listener's pure pieces (phrase, endpoint, WAV,
#            settings, model choice) - the mic and the native gate are hardware

use strict;
use warnings;

use FindBin;
use Test::More;

my $root = "$FindBin::Bin/..";
my $suite = "$root/desktop/tests/test_voice.py";

plan skip_all => 'the desktop voice listener is not in this tree'
	unless -f "$root/desktop/jawnos_desktop/voice.py" && -f $suite;

my $python = `command -v python3 2>/dev/null`;
chomp $python;
plan skip_all => 'python3 is not installed' unless length $python;

my $output = qx{cd "$root" && "$python" -m unittest discover -s desktop/tests -p 'test_voice.py' 2>&1};
my $status = $? >> 8;
is($status, 0, 'the desktop voice listener unit tests pass')
	or diag($output);

$output = qx{cd "$root" && "$python" -m unittest discover -s desktop/tests -p 'test_placement.py' 2>&1};
$status = $? >> 8;
is($status, 0, 'the floating Jawn placement tests pass')
	or diag($output);

$output = qx{cd "$root" && "$python" -m unittest discover -s desktop/tests -p 'test_companion.py' 2>&1};
$status = $? >> 8;
is($status, 0, 'the floating Jawn lifetime tests pass')
	or diag($output);

$output = qx{cd "$root" && "$python" -m unittest discover -s desktop/tests -p 'test_desktop_obstacles.py' 2>&1};
$status = $? >> 8;
is($status, 0, 'the desktop obstacle parser and watcher tests pass')
	or diag($output);

$output = qx{cd "$root" && "$python" -m unittest discover -s desktop/tests -p 'test_voice_service.py' 2>&1};
$status = $? >> 8;
is($status, 0, 'the listener lifetime and session marker tests pass')
	or diag($output);

$output = qx{cd "$root" && "$python" -m unittest discover -s desktop/tests -p 'test_circle_shape.py' 2>&1};
$status = $? >> 8;
is($status, 0, 'the circled-area shape classification tests pass')
	or diag($output);

done_testing();

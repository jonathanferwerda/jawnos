# tests-for: desktop/jawnos_desktop/shell.py desktop/tests/test_shell_notices.py docs/desktop-wayland.md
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

done_testing();

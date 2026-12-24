# tests-for: scripts/desktop_x11.pl
# covers:    the Guide desktop reader's compositor actions: fullscreen state
#            from the IPC list and idempotent maximize/unmaximize commands.

use strict;
use warnings;

use FindBin;
use Test::More;
use File::Slurp qw(read_file);

my $root = "$FindBin::Bin/..";
my $desktop = read_file("$root/scripts/desktop_x11.pl");

like($desktop, qr/fullscreen => \$w->\{'fullscreen'\} \? 1 : 0/,
	'the compositor row keeps the fullscreen flag');
like($desktop, qr/my \$command = compositor_action_command\(\$act,/,
	'the action maps with the window state');
like($desktop, qr/return \$fullscreen \? '' : "fullscreen \$id" if \$act eq 'maximize';/,
	'maximize skips a redundant toggle');
like($desktop, qr/return \$fullscreen \? "fullscreen \$id" : '' if \$act eq 'unmaximize';/,
	'and unmaximize only toggles when maximized');
like($desktop, qr/return "page-action \$id close" if \$act eq 'close_window';/,
	'page close queues the page close action');
like($desktop, qr/return "page-action \$id minimize" if \$act eq 'minimize';/,
	'page minimize queues the page minimize action');
like($desktop, qr/return \$fullscreen \? '' : "page-action \$id fullscreen"/,
	'page maximize skips a redundant full-viewport toggle');
like($desktop, qr/return \$fullscreen \? "page-action \$id fullscreen" : ''/,
	'and page unmaximize only toggles when full screen');
like($desktop, qr/\$minimized \? "page-action \$id minimize" : "page-focus \$id"/,
	'page restore brings a minimized row back');
like($desktop, qr/^sub compositor_reply \{$/m,
	'compositor JSON replies have a pure parser');
like($desktop, qr/return compositor_reply\(\$line\);/,
	'and compositor_request surfaces JSON error replies');

my $out = `perl '$root/scripts/desktop_x11.pl' --selftest 2>&1`;
is($? >> 8, 0, 'desktop_x11.pl --selftest passes') or diag($out);
like($out, qr/"ok":1/, 'and reports ok');

done_testing();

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

my $out = `perl '$root/scripts/desktop_x11.pl' --selftest 2>&1`;
is($? >> 8, 0, 'desktop_x11.pl --selftest passes') or diag($out);
like($out, qr/"ok":1/, 'and reports ok');

done_testing();

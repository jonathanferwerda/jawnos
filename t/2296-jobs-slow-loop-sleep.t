#!/usr/bin/perl
# tests-for: perl/jobs.pl
# covers:    the slow loops resident sleeps until the next slot falls due
#            (bounded at ten seconds for the heartbeat lease) instead of
#            polling every fixed five seconds.

use strict;
use warnings;

use FindBin;
use File::Slurp qw(read_file);
use Test::More;

my $root = "$FindBin::Bin/..";
my $jobs = read_file("$root/perl/jobs.pl");

my ($body) = $jobs =~ /(sub job_slow_loops \{.*?\n\})/s;
ok($body, 'the slow loops resident is still one named job');

unlike($body, qr/^\t\tsleep 5;$/m, 'the fixed five-second poll is gone');

like($body, qr/my \$next_due;/, 'it finds the earliest due slot');
like($body, qr/\$next_due = \$due_at if !defined \$next_due \|\| \$due_at < \$next_due;/,
	'as the minimum over the due table');
like($body, qr/my \$wait = defined \$next_due \? \$next_due - time : 10;/,
	'the wait is until that slot (ten seconds when the table is empty)');
like($body, qr/\$wait = 10 if \$wait > 10;/, 'the wait never exceeds ten seconds');
like($body, qr/\$wait = 1 if \$wait < 1;/, 'and never spins at zero');
like($body, qr/^\t\tsleep \$wait;$/m, 'the loop sleeps that wait');

# The ten-second cap rests on the shortest slot cadence and the lease: no
# slow loop is due more often than once every ten seconds, and the heartbeat
# is throttled to ten seconds under a 25-minute lease (t/120).
my ($table) = $jobs =~ /(my \@slow_loops = \(.*?\n\t\);)/s;
ok($table, 'the slow loop table is readable');
my @everys = $table =~ /every => (\d+)/g;
ok(scalar(@everys) > 10, 'the table names its every values');
my @too_fast = grep { $_ < 10 } @everys;
is(scalar(@too_fast), 0, 'no slot is due more often than the ten-second sleep cap');
like($table, qr/every => 10,/, 'and the ten-second slots are there, so the cap is the shortest slot');

# The lease renews at the top of every turn and after every run, so a ten
# second wait never lets it go stale.
like($body, qr/while \(1\) \{\n\t\t&subs::subprocessor_heartbeat\(\);/,
	'the turn still heartbeats first');
like($body, qr/eval \{ \$loop->\{'run'\}->\(\); \};\n(?:\t+#.*\n)*\t+&subs::subprocessor_heartbeat\(\);/,
	'and renews the lease after each run');

done_testing();

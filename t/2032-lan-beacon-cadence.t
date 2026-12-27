#!/usr/bin/perl
# tests-for: perl/jobs.pl
# covers:    the LAN presence beacon sends promptly after start, then repeats
#            on a low-power cadence, still heartbeating and sending each pass.

use strict;
use warnings;

use FindBin;
use File::Slurp qw(read_file);
use Test::More;

my $root = "$FindBin::Bin/..";
my $jobs = read_file("$root/perl/jobs.pl");

my ($beacon) = $jobs =~ /(sub job_lan_presence_beacon \{.*?\n\})/s;
ok($beacon, 'the LAN presence beacon is still one named job');
like($beacon, qr/^\tsleep 6;/m,
	'the first notice goes out promptly after start');
like($beacon,
	qr/while \(1\) \{\s*&subs::subprocessor_heartbeat\(\);\s*eval \{ &subs::lan_presence_send\(\); \};\s*sleep &subs::power_phone_saver_delay\(15\);\s*\}/s,
	'the loop heartbeats, sends a notice, then waits the fifteen-second cadence (four times with the phone saver)');
unlike($beacon, qr/\bsleep 5;/,
	'and no longer wakes the LAN every five seconds');
like($jobs, qr/'lan presence beacon' => \\&job_lan_presence_beacon/,
	'the job stays registered by its President name');

done_testing();

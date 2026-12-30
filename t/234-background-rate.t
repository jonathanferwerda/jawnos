#!/usr/bin/perl
# tests-for: lib/JawnOS/Domain/Lan.pm lib/JawnOS/Domain/House.pm perl/President.pl perl/jobs.pl
use strict;
use warnings;

use FindBin;
use File::Slurp qw(read_file);
use Test::More;

my $root = "$FindBin::Bin/..";
my $lan  = read_file("$root/lib/JawnOS/Domain/Lan.pm");

like($lan, qr/our %lan_presence_applied_at;/, 'the listener keeps a per-source stamp');
like($lan, qr/sub lan_presence_due \{/, 'the rate gate is its own sub');
like($lan, qr/\$lan_presence_applied_at\{\$ip\}/, 'the stamp is keyed by source address');
like($lan, qr/\$sock->blocking\(0\);/, 'the listener socket does not block');
like($lan, qr/if \(\$busy\) \{\n\s*sleep 1;/, 'a busy stream is batched once a second');
like($lan, qr/\$ready->can_read\(15\)/, 'an idle listener answers the first datagram at once');
like($lan, qr/my \$busy = 0;/, 'the listener starts idle');
like($lan, qr/\$pending\{\$ip\}\{\$data =~/, 'the newest of each kind per source is kept');
like($lan, qr/last unless defined \$peer;/, 'the drain stops at EAGAIN');
like($lan, qr/my \$window = \$type eq 'jawnos-nav' \? 5 : 1;/, 'navigation is applied at most every five seconds');
like($lan, qr/&lan_presence_due\(\$ip \. '\|' \. \$type, time\(\), \$window\)/, 'the gate is keyed by source and kind');

my $house = read_file("$root/lib/JawnOS/Domain/House.pm");
like($house, qr/our %lan_presence_fingerprint;/, 'presence keeps a per-peer fingerprint');
like($house, qr/my \$fingerprint = join .*?keys %\{\$msg\};/s, 'the fingerprint covers the beacon fields');
like($house, qr/if \(ref \$seen eq 'ARRAY' && \$seen->\[0\] eq \$fingerprint/, 'an unchanged beacon returns before the row work');
like($house, qr/< 60000\)/, 'a full pass is forced once a minute');
like($house, qr/\$lan_presence_fingerprint\{\$fingerprint_key\} = \[\$fingerprint, &rightNow\(\)\];/, 'only a verified message is remembered');
like($house, qr/nonce\|signatorial\|sig/, 'the signature is excluded from the fingerprint');
like($house, qr/our %lan_presence_last_at;/, 'a quiet peer is tracked');
like($house, qr/\$quiet > 10000/, 'a returning peer wakes the reconnector');

my $jobs = read_file("$root/perl/jobs.pl");
my ($levels) = $jobs =~ /(sub job_house_levels \{.*?\n\})/s;
ok($levels, 'the house levels loop is still one block');
like($levels, qr/\bsleep &subs::power_phone_saver_delay\(5\);/, 'the fast levels slice waits five seconds (four times with the phone saver)');
unlike($levels, qr/\bsleep 2;/, 'and no longer wakes every two seconds');

my ($utility_job) = $jobs =~ /(sub job_utility_functions \{.*?\n\})/s;
ok($utility_job, 'the utility functions job is still one block');
like($utility_job, qr/Mojo::IOLoop->recurring\(10 => sub \{/,
	'the utility functions heartbeat/status timer wakes every ten seconds');
unlike($utility_job, qr/Mojo::IOLoop->recurring\(2 => sub \{/,
	'and not every two seconds');
my ($whisper_job) = $jobs =~ /(sub job_whisper_server \{.*?\n\})/s;
ok($whisper_job, 'the whisper server job is still one block');
like($whisper_job, qr/if \(\$server_pid \|\| \$recent\) \{/,
	'the whisper port probe runs only when it can decide a start or stop');

done_testing();

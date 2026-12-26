# tests-for: lib/JawnOS/Domain/Land.pm
# covers:    the quick landing-queue watcher answers an unchanged queue
#            from a small stamp instead of decoding the megabyte of history;
#            the stamp round-trips, and only a local queue on the same mtime
#            matches.

use strict;
use warnings;

use FindBin;
use lib "$FindBin::Bin/lib", "t/lib";
use Test::More;
use File::Temp qw(tempdir);
use File::Slurp qw(read_file);
use RepoSource;

my $root = repo_root();
require "$root/lib/JawnOS/Domain/Land.pm";

my $dir = tempdir(CLEANUP => 1);
my $cache = "$dir/land_queue.json";
my $snap = {
	dir           => "$dir/queue",
	dir_mtime     => 1_797_483_055,
	source        => 'local',
	counts        => { queued => 1, running => 2 },
	total         => 3,
	history_total => 4,
	fetched_at    => 99,
};

ok(subs::land_queue_stamp_write($snap, 'sig|1', $cache), 'the stamp is written');
ok(-e "$cache.stamp", 'beside the snapshot');

my $stamp = subs::land_queue_stamp_read($cache);
ok(ref $stamp eq 'HASH', 'and reads back');
is($stamp->{'dir_mtime'}, 1_797_483_055, 'with the queue directory mtime');
is($stamp->{'signature'}, 'sig|1', 'and the signature');
is_deeply($stamp->{'counts'}, { queued => 1, running => 2 }, 'and the counts');
is($stamp->{'history_total'}, 4, 'and the history total');
ok(defined $stamp->{'structure'}, 'and the structure signature');
is($stamp->{'progress_sig'}, '', 'with no suite progress record beside the queue');

ok(subs::land_queue_stamp_matches($stamp, "$dir/queue", 1_797_483_055),
	'a local stamp on the same mtime matches');
ok(!subs::land_queue_stamp_matches($stamp, "$dir/queue", 1_797_483_056),
	'a moved directory misses');
ok(!subs::land_queue_stamp_matches($stamp, "$dir/other", 1_797_483_055),
	'a different queue misses');
ok(!subs::land_queue_stamp_matches({ %$stamp, source => 'remote' }, "$dir/queue", 1_797_483_055),
	'a remote answer is never treated as a local quiet queue');
ok(!subs::land_queue_stamp_matches(undef, "$dir/queue", 1_797_483_055),
	'no stamp misses');
ok(!subs::land_queue_stamp_matches($stamp, '', 1_797_483_055),
	'a machine with no queue misses');

# The full cache write maintains the stamp, so the next tick can skip the read.
ok(subs::land_queue_cache_write($snap, 'sig|1', $cache), 'the snapshot cache is written');
ok(-e "$cache.stamp", 'and its stamp with it');
is(subs::land_queue_stamp_read($cache)->{'signature'}, 'sig|1', 'with the same signature');

# The watcher asks the stamp before it builds or decodes anything.
my $land = read_file("$root/lib/JawnOS/Domain/Land.pm");
my ($watcher) = $land =~ /(sub land_queue_watch_tick\s*\{.*?\n\})/s;
ok($watcher, 'the watcher is readable');
my $stamp_at = index($watcher, 'land_queue_stamp_matches');
my $snap_at  = index($watcher, 'land_queue_snapshot');
ok($stamp_at >= 0 && $snap_at > $stamp_at, 'the stamp is checked before the snapshot');
like($watcher, qr/live, unchanged/, 'and an unchanged queue says so without a rebuild');
like($watcher, qr/summary\s*=>\s*1/, 'and a changed queue asks only for summary rows');
like($watcher, qr/\$_land_watch_relay->/, 'the watcher relays through the target helper');
like($land, qr/sub land_queue_watch_targets\b/, 'the helper finds IDE Land screens from the rosters');
like($land, qr/sub land_queue_relay_post\b/, 'and pushes changes over the signed peer rail');
like($watcher, qr/land_queue_summary_cached/, 'a quiet queue still relays new targets from the small sidecar');
unlike($watcher, qr/land_queue_cache_read/, 'without decoding the full cache itself');
like($land, qr/&land_queue_stamp_write\(\$snap, \$signature, \$path\) if \$ok/,
	'every cache write maintains the stamp');

done_testing();

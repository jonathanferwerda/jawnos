# tests-for: lib/JawnOS.pm lib/JawnOS/Controller/ lib/JawnOS/Domain/Remote.pm lib/JawnOS/Domain/Sync.pm lib/JawnOS/Manager.pm lib/JawnOS/Manager/ lib/JawnOS/Routes.pm lib/JawnOS/Routes/ perl/Manager.pl
# covers:    `subs::remote_upgrade_marker_state` is the one place this machine's pull marker is interpreted (the reconnecto...

use strict;
use warnings;

use FindBin;
use lib "$FindBin::Bin/lib", "t/lib";
use Test::More;
use JawnOSTest;
use RepoSource;

# `subs::remote_upgrade_marker_state` is the one place this machine's pull
# marker is interpreted (the reconnector, the Upgrade route, remote_upgrade and
# the negotiator all read it through subs::remote_upgrade_lock_state).
#
# Regression: Mojo::IOLoop::subprocess forks on the *next* tick, so the caller
# writes `running:claim` before any child exists. That claim used to carry the
# caller's pid; if the fork never happened (a restart took the tick, a failed
# fork) the marker looked like a live pull for the full thirty-minute bound and
# blocked every automatic sync - the reason Upgrade had to be pressed by hand.
# A claim must hold only briefly, while a live pid keeps the long bound.

my $now = JawnOSTest::ts(2026, 10, 30, 12, 0, 0);

sub state {
	my ($value, $age_ms, $alive) = @_;
	return subs::remote_upgrade_marker_state($value, $now - ($age_ms || 0), $now, $alive);
}

is(state('', 0, 0)->{'flag'}, '', 'an empty marker is idle');
ok(!state('', 0, 0)->{'busy'}, 'an empty marker does not hold the pull');

is(state('inactive', 0, 0)->{'flag'}, 'inactive', 'the panel clear value is kept');
ok(!state('inactive', 0, 0)->{'busy'}, 'inactive does not hold the pull');

my $claim = state('running:claim', 0, 0);
is($claim->{'flag'}, 'running', 'a claim keeps the running flag');
is($claim->{'claim'}, 1, 'a claim is recognised');
ok(!$claim->{'live'}, 'a claim is not a live owner');
is($claim->{'bound'}, 120000, 'a claim expires in two minutes');
ok($claim->{'busy'}, 'a fresh claim holds the pull');

ok(state('running:claim', 119000, 0)->{'busy'}, 'a claim is still held just inside its bound');
ok(!state('running:claim', 121000, 0)->{'busy'}, 'a claim whose fork never ran stops blocking after two minutes');

my $live = state('running:4242', 0, 1);
ok($live->{'live'}, 'a numeric pid with kill 0 is a live owner');
is($live->{'bound'}, 1800000, 'a live owner keeps the long bound');
ok($live->{'busy'}, 'a live owner holds the pull');
ok(state('running:4242', 29 * 60 * 1000, 1)->{'busy'}, 'a live owner still holds just inside thirty minutes');
ok(!state('running:4242', 31 * 60 * 1000, 1)->{'busy'}, 'a live owner that is far too old stops blocking');

my $dead = state('running:4242', 0, 0);
ok(!$dead->{'live'}, 'a pid that is gone is not a live owner');
ok(!$dead->{'busy'}, 'a dead owner does not hold the pull');

my $legacy = state('running', 0, 0);
is($legacy->{'claim'}, 1, 'a bare running marker from an older build is a claim');
ok($legacy->{'busy'}, 'a fresh bare running marker holds the pull');
ok(!state('running', 11 * 60 * 1000, 0)->{'busy'}, 'a stale bare running marker stops blocking');

my $odd = state('running:claim:7', 0, 0);
is($odd->{'claim'}, 1, 'a claim with a trailing field is still a claim');
ok($odd->{'busy'}, 'an odd claim value is still bounded');

# A pull interrupted by an app update or a tree restart leaves the marker
# behind, and every peer then hears "merging" and skips this machine's newer
# rows until the bound expires (the phone hid six appointments this way on
# 2026-10-31). At boot a marker no live process owns is dropped at once.
ok(subs::remote_upgrade_marker_reapable({ value => 'running:4242', busy => 0 }),
	'a marker whose owner is gone can be reaped at boot');
ok(!subs::remote_upgrade_marker_reapable({ value => 'running:4242', busy => 1 }),
	'a live pull keeps its marker');
ok(!subs::remote_upgrade_marker_reapable({ value => '', busy => 0 }),
	'an empty marker is not rewritten');
ok(subs::remote_upgrade_marker_reapable({ value => 'running', busy => 0 }),
	'an expired bare marker can be reaped');
ok(!subs::remote_upgrade_marker_reapable(undef), 'a missing row is not reaped');

my $manager = manager_source();
like($manager, qr/remote_upgrade_marker_reapable\(/,
	'the manager reaps a dead pull marker as the tree comes up');

# One silent peer must not hold the sync slot for the pull-sized timeout. The
# reconnector's agent gets short bounds, and a per-peer alarm skips a call that
# ignores them; the pull forks and builds its own agent, so its long bound is
# untouched.
like($manager, qr/auth_test => 'yes', pass => 1/, 'the reconnector asks for the short pass timeouts');
like($manager, qr/alarm\(60\)/, 'and bounds each peer with an alarm');
like($manager, qr/did not answer within 60s/, 'a timed-out peer is named in the log');
my $remote_source = do {
	open(my $fh, '<', repo_root() . '/lib/JawnOS/Domain/Remote.pm') or die $!;
	local $/;
	<$fh>;
};
like($remote_source, qr/\$data->\{'pass'\} && \$rm->\{'ua'\}/, 'remote_useragent_maker has a pass mode');
like($remote_source, qr/inactivity_timeout\(15\)/, 'that shortens the pass inactivity bound');

# Fix B: one peer, one label. sync_stalled groups failures by `peer`, so a job
# must be labeled with the peer's identity (the eight-char signatorial), not the
# address it dialled - otherwise a DHCP move looks like a new peer and latches
# the watchdog. The address stays in the note so the panel still says where the
# pull dialled. Part09's trace already uses the same eight-char convention.
my $sync_source = do {
	open(my $fh, '<', repo_root() . '/lib/JawnOS/Domain/Sync.pm') or die $!;
	local $/;
	<$fh>;
};
like($manager, qr/peer_signatorial\s*=>/, 'the reconnector hands the job the peer signatorial');
like($manager, qr/peer_address\s*=>/, 'and the address for the note');
like($manager, qr/substr\(\s*\$peer_sig,\s*0,\s*8\s*\)/, 'the pull labels its job with an eight-char signatorial');
like($manager, qr/pulling via /, 'the note keeps the address the pull dialled');
like($sync_source, qr/\$peer = substr\(\$data->\{'signatorial'\}, 0, 8\)/,
	'sync_job_start treats the signatorial, not the address, as the peer identity');
like($sync_source, qr/group by peer/, 'sync_stalled still groups by that peer identity');

# And the identity rule itself: a caller that knows the signatorial stores the
# eight-char prefix and keeps the address in the note; one that knows only an
# address keeps the address as today.
{
	my @queries;
	local *subs::db_query = sub { push @queries, [@_]; return };
	subs::sync_job_start({
		direction   => 'pull',
		peer        => '192.168.1.108',
		signatorial => 'abcdef1234567890',
		note        => 'pulling via 192.168.1.108',
	});
	my ($insert) = grep { ($_->[0] || '') =~ /insert or replace into sync_jobs/ } @queries;
	ok($insert, 'the job start writes a sync_jobs row');
	is($insert->[3], 'abcdef12', 'a known signatorial becomes the eight-char peer label');
	is($insert->[8], 'pulling via 192.168.1.108', 'the address stays in the note');
}
{
	my @queries;
	local *subs::db_query = sub { push @queries, [@_]; return };
	subs::sync_job_start({ direction => 'pull', peer => '192.168.1.77', note => 'pulling' });
	my ($insert) = grep { ($_->[0] || '') =~ /insert or replace into sync_jobs/ } @queries;
	is($insert->[3], '192.168.1.77', 'no signatorial falls back to the address');
}

done_testing();

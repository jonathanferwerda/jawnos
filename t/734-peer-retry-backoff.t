#!/usr/bin/perl
# tests-for: lib/JawnOS/Domain/Remote.pm lib/JawnOS/Domain/Lan.pm lib/JawnOS/Domain/Embedded.pm lib/JawnOS/Domain/Loader.pm lib/JawnOS/Manager/Part36.pm lib/JawnOS/Controller/manager_misc4.pm
# covers:    A peer that just failed a relay or a probe is held off for minutes
#            (five, doubling, capped, with jitter) instead of being dialled on
#            every appointment write, availability forward, queue drain and
#            reconnect pass; a priority change stays queued while the peer is
#            held, a targeted action and a successful inbound frame clear the
#            hold at once, and an HTTP answer or a refusal is a live peer, not a
#            transport miss, except a 404 for the relayed route, which holds it.

use strict;
use warnings;
no warnings 'once';

use FindBin;
use lib "$FindBin::Bin/lib", "t/lib";
use Test::More;
use File::Slurp qw(read_file);
use Mojo::JSON qw(decode_json encode_json);
use JawnOSTest;
use RepoSource;

my $root = repo_root();
require "$root/lib/JawnOS/Domain/Remote.pm";
require "$root/lib/JawnOS/Domain/Lan.pm";
subs::preload('stale_action_ms');

# --- the helper's own window -------------------------------------------------
{
	my %retry;
	my $now = 1_800_000_000_000;
	no warnings 'redefine';
	local *subs::cache_get  = sub { my ($p) = @_; return $retry{ $p->{'subcontext'} }; };
	local *subs::cache_set  = sub { my ($p, $d) = @_; $retry{ $p->{'subcontext'} } = $d; return 1; };
	local *subs::rightNow   = sub { return $now; };

	my $sig = 'a' x 32;
	ok(!subs::peer_retry_blocked($sig), 'a peer that has not failed is never held');
	is(subs::peer_retry_ok($sig), 0, 'clearing an unheld peer is a no-op');

	my $until = subs::peer_retry_failed($sig);
	ok(subs::peer_retry_blocked($sig), 'a failed peer is held');
	ok($until > $now + 270_000 && $until < $now + 330_000,
		'the first window is about five minutes, with only a little jitter');
	is($retry{$sig}->{'failures'}, 1, 'the state counts the failure');

	$until = subs::peer_retry_failed($sig);
	ok($until > $now + 540_000 && $until < $now + 660_000,
		'a second failure doubles the window');
	is($retry{$sig}->{'failures'}, 2, 'and counts it');

	for (1 .. 8) { subs::peer_retry_failed($sig); }
	my $state = $retry{$sig};
	ok($state->{'until'} <= $now + 990_000,
		'the window is capped at fifteen minutes, plus no more than the jitter');
	ok($state->{'until'} >= $now + 810_000,
		'and stays near the cap instead of growing forever');

	ok(subs::peer_retry_ok($sig), 'an answer clears the hold');
	ok(!subs::peer_retry_blocked($sig), 'and the peer is asked again at once');
	is($retry{$sig}->{'failures'}, 0, 'the failure count is reset');

	# A malformed name is never stored or held.
	ok(!subs::peer_retry_blocked('not-a-signatorial'), 'a malformed name is never held');
	is(subs::peer_retry_failed('not-a-signatorial'), 0, 'and a failure is not recorded for it');

	# The window has elapsed: the peer is due again even before a success.
	$retry{$sig} = { failures => 1, until => $now - 1 };
	ok(!subs::peer_retry_blocked($sig), 'an elapsed window is no longer a hold');
}

# --- the queue leaves a held peer queued, and a targeted drain frees it -------
{
	my (%store, %retry);
	my $now = 1_800_000_000_000;
	my $sig_a = 'a' x 32;
	my $sig_b = 'b' x 32;

	{ package FakeRetryDb;
	  sub new { return bless { rows => $_[1] }, $_[0] }
	  sub hashes { return $_[0]->{'rows'} }
	  sub rows { return $_[0]->{'rows'} }
	}

	my $queue = sub {
		my $raw = $store{'remote_relay_queue'};
		return [] unless defined $raw && length $raw;
		my $q = eval { decode_json $raw };
		return ref $q eq 'ARRAY' ? $q : [];
	};

	no warnings 'redefine';
	local *subs::setting_grabber = sub { my ($a) = @_; return $store{ $a->{'setting'} }; };
	local *subs::setting_setter  = sub { my ($a) = @_; $store{ $a->{'setting'} } = $a->{'value'}; return 1; };
	local *subs::rightNow        = sub { return $now; };
	local *subs::device_setter   = sub { return 'computer'; };
	local *subs::cache_get       = sub { my ($p) = @_; return $retry{ $p->{'subcontext'} }; };
	local *subs::cache_set       = sub { my ($p, $d) = @_; $retry{ $p->{'subcontext'} } = $d; return 1; };
	local *subs::db_query        = sub {
		my ($sql, @args) = @_;
		return FakeRetryDb->new([ { signatorial => $args[0] } ])
			if defined $sql && $sql =~ /select signatorial from remote_machines/;
		return FakeRetryDb->new([]);
	};
	local *subs::db_update       = sub { return 1; };
	local *subs::db_delete       = sub { return 1; };

	$store{'remote_relay_queue'} = encode_json([]);
	subs::remote_relay_queue_push({
		path => '/manager/silence/peer', remote_uuid => 'uuid-a', signatorial => $sig_a,
		key => 'a', params => {}, expect_json => 1, priority => 1,
	});
	subs::remote_relay_queue_push({
		path => '/manager/silence/peer', remote_uuid => 'uuid-b', signatorial => $sig_b,
		key => 'b', params => {}, expect_json => 1, priority => 1,
	});

	subs::peer_retry_failed($sig_b);
	my @sent;
	local *subs::relay_headless = sub { push @sent, $_[0]->{'signatorial'}; return '{"ok":1}' };

	is(subs::remote_relay_queue_run(), 1, 'a general drain delivers the live peer');
	is_deeply(\@sent, [ $sig_a ], 'and does not dial the held peer');
	my $q = $queue->();
	is(scalar @{$q}, 1, 'the held peer\'s item stays queued');
	is($q->[0]->{'key'}, 'b', 'the untouched item is the held peer\'s');

	# A newer change to the same setting still supersedes the queued copy while
	# the peer is held, so it receives the value the House holds now.
	subs::remote_relay_queue_push({
		path => '/manager/silence/peer', remote_uuid => 'uuid-b', signatorial => $sig_b,
		key => 'b', params => { active => 1 }, expect_json => 1, priority => 1,
	});
	$q = $queue->();
	is(scalar @{$q}, 1, 'the newer change replaces the queued copy');
	is($q->[0]->{'params'}->{'active'}, 1, 'and carries the newer value');

	@sent = ();
	is(subs::remote_relay_queue_run({ only_signatorial => $sig_b }), 1,
		'a targeted drain (the peer is back) delivers it');
	is_deeply(\@sent, [ $sig_b ], 'and it is the only peer dialled');
	is(scalar @{ $queue->() }, 0, 'the queue is empty');
	ok(!subs::peer_retry_blocked($sig_b), 'the targeted drain cleared the hold');
}

# --- the hold is wired into every periodic rail ------------------------------
my $remote   = read_file("$root/lib/JawnOS/Domain/Remote.pm");
my $lan      = read_file("$root/lib/JawnOS/Domain/Lan.pm");
my $embedded = read_file("$root/lib/JawnOS/Domain/Embedded.pm");
my $part36   = read_file("$root/lib/JawnOS/Manager/Part36.pm");
my $misc4    = read_file("$root/lib/JawnOS/Controller/manager_misc4.pm");
my $loader   = read_file("$root/lib/JawnOS/Domain/Loader.pm");

like($remote, qr/if \(!\$remote_uuid && length \$rsig && &peer_retry_blocked\(\$rsig\)\)/,
	'the broadcast relay passes over a held peer');
like($remote, qr/\$priority_enqueue->\(\$rm\) if \$priority_key && \$relay_origin;/,
	'a held peer still keeps its priority change on the queue');
like($remote, qr/&peer_retry_failed\(\$rsig\)\s*\n\s*if length \$rsig && \(.*\$failure eq 'no answer'.*HTTP 404.*\);/s,
	'a transport miss or a 404 for the relayed route earns the hold');
like($remote, qr/&peer_retry_failed\(\$rsig\) if length \$rsig && \$refused =~ \/\^HTTP 404\\b\/;/,
	'a GET relay holds a peer that answers 404 for the route');
like($remote, qr/if \(length \$answered\) \{\s*&peer_retry_ok\(\$rsig\)/s,
	'an answering route clears the hold');

like($lan, qr/&subs::peer_retry_ok\(\$only_sig\);/, 'a per-peer drain clears the hold');
like($lan, qr/&subs::peer_retry_blocked\(\$item_sig\)/, 'a general drain leaves a held peer queued');

like($embedded, qr/sub levels_peer_announced \{.*?&subs::peer_retry_ok\(\$sig\);/s,
	'a peer frame clears the relay hold at once');
like($embedded, qr/next if length \$rsig && &subs::peer_retry_blocked\(\$rsig\);/,
	'the availability announce passes over a held peer');
like($embedded, qr/&subs::peer_retry_failed\(\$rsig\) if length \$rsig;/,
	'and records a transport miss');

like($part36, qr/next if &subs::peer_retry_blocked\(\$rm->\{'signatorial'\}\);/,
	'the reconnect pass passes over a held peer');
like($part36, qr/&subs::peer_retry_failed\(\$rm->\{'signatorial'\}\);/,
	'a peer that does not answer earns the hold');
like($part36, qr/&subs::peer_retry_ok\(\$rm->\{'signatorial'\}\);/,
	'and a reachable peer clears it');

like($misc4, qr/&subs::peer_retry_ok\(\$signatorial\);/,
	'a tunnel dial-in is an inbound frame that clears the hold');

ok(subs::provides('peer_retry_blocked'), 'the helper is in the domain loader');
ok(subs::provides('peer_retry_failed'), 'and its failure recorder');
ok(subs::provides('peer_retry_ok'), 'and its recovery');
like($loader, qr/peer_retry_blocked/, 'the loader maps the helper by name');

# --- and everything still compiles ------------------------------------------
my $perl = $^X;
foreach my $file (qw(
	lib/JawnOS/Domain/Remote.pm
	lib/JawnOS/Domain/Lan.pm
	lib/JawnOS/Domain/Embedded.pm
	lib/JawnOS/Domain/Loader.pm
	lib/JawnOS/Manager/Part36.pm
	lib/JawnOS/Controller/manager_misc4.pm
)) {
	my $out = `$perl -I"$root" -c "$root/$file" 2>&1`;
	ok(($out =~ /syntax OK/), "$file compiles") or diag($out);
}

done_testing();

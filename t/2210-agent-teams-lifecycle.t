#!/usr/bin/perl
# tests-for: lib/JawnOS/Domain/Peasantry.pm lib/JawnOS/Domain/Loader.pm perl/utility_jobs.pl
# covers:    Peasantry S12 (board job 00000374, epic 00000276/00000373): the
#            claim-board watcher drives a throttled lifecycle sweep that reaps
#            expired team assignment leases (requeue + one high leader note) and
#            expired idle peasants from the pool without a manual reap.
#
# suite: fresh-perl
# The lease/reap pass takes the shared board lock; run in a clean interpreter
# (same reason as t/2124-agent-teams-wake.t).

use strict;
use warnings;
use utf8;

use FindBin;
use lib "$FindBin::Bin/../lib";
use File::Path qw(make_path);
use File::Slurp qw(read_file);
use File::Temp qw(tempdir);
use Test::More;

my $root = "$FindBin::Bin/..";
chdir $root or die "cannot chdir to $root: $!";

require JawnOS::Domain::Loader;
require JawnOS::Domain::GuideCharacters;
require JawnOS::Domain::AgentTeams;
require JawnOS::Domain::Peasantry;

local *subs::agent_peasant_resolve_model = sub {
	my ($char, %a) = @_;
	return {
		model => 'local:deep', requested => 'local:deep', source => 'profile',
		reason => 'high reasoning model', character => $char,
		profile => { reasoning => 5, speed => 2, tools => 4, context => 4, vision => 2, cost => 2 },
	};
};

my $common = tempdir(CLEANUP => 1);
make_path("$common/agent-claims");

sub roster {
	my ($id) = @_;
	my ($r, $e) = subs::agent_team_load($common, $id);
	die "load failed: $e" if $e || !$r;
	return $r;
}

sub expire_lease {
	my ($id, $corr, $ago) = @_;
	$ago //= 30;
	my $r = roster($id);
	die "no assignment $corr" unless $r->{'assignments'}{$corr};
	$r->{'assignments'}{$corr}{'lease_until'} = time() - $ago;
	subs::agent_team_save($common, $r);
}

# ---- team with one expired and one live assignment --------------------------
my ($team, $terr) = subs::agent_team_create($common, id => 'web1', leader => 'lead-s12');
ok(ref $team eq 'HASH' && !$terr, 'team web1 created') or diag($terr // '');
subs::agent_team_add_member($common, 'web1', 'worker-lost', role => 'worker');
subs::agent_team_add_member($common, 'web1', 'worker-live', role => 'worker');
subs::agent_team_add_member($common, 'web1', 'worker-stale', role => 'worker');
{
	my $r0 = roster('web1');
	$r0->{'members'}{'worker-stale'}{'last_seen'} = time() - 7200;
	subs::agent_team_save($common, $r0);
}

my ($a1, $ae1) = subs::agent_team_send($common, 'web1', 'lead-s12', 'team:web1/worker-lost',
	'lost slice', type => 'assign', priority => 'high');
ok(!$ae1 && $a1, 'assign to worker-lost sent') or diag($ae1 // '');
my $corr_lost = $a1->{'correlation_id'};
my ($a2, $ae2) = subs::agent_team_send($common, 'web1', 'lead-s12', 'team:web1/worker-live',
	'live slice', type => 'assign', priority => 'high');
ok(!$ae2 && $a2, 'assign to worker-live sent') or diag($ae2 // '');
my $corr_live = $a2->{'correlation_id'};
ok($corr_lost && $corr_live, 'two assignment correlations');
expire_lease('web1', $corr_lost);

# ---- one expired idle peasant and one fresh one -----------------------------
my ($p_old, $pe_old) = subs::agent_peasant_register($common, agent => 'peasant-old', ttl => 60);
ok(ref $p_old eq 'HASH' && !$pe_old, 'expired peasant registered') or diag($pe_old // '');
my $old = subs::agent_peasant_load($common, 'peasant-old');
$old->{'parked_at'} = time() - 4000;
$old->{'lease_until'} = time() - 100;
subs::agent_peasant_write($common, $old);
my ($p_new, $pe_new) = subs::agent_peasant_register($common, agent => 'peasant-new', ttl => 1800);
ok(ref $p_new eq 'HASH' && !$pe_new, 'fresh peasant registered') or diag($pe_new // '');

# ---- first sweep reaps both ------------------------------------------------
my $state = "$common/lifecycle.json";
my $now = time() + 2;
my $first = subs::agent_peasant_lifecycle_tick($common,
	now => $now, state_path => $state, agent => 'watch');
ok(ref $first eq 'HASH' && $first->{'ok'}, 'first lifecycle sweep ok')
	or diag(($first && $first->{'error'}) // 'no answer');
is($first->{'throttled'}, 0, 'first sweep was not throttled');
is($first->{'teams'}, 1, 'one expired team assignment reaped');
is($first->{'peasants'}, 1, 'one expired idle peasant reaped');
is($first->{'retired_count'}, 1, 'one stale roster member retired');
my ($stale_row) = grep { ($_->{'agent'} // '') eq 'worker-stale' } @{ $first->{'retired'} || [] };
ok($stale_row && ($stale_row->{'team'} // '') eq 'web1', 'the retired row names the stale member on web1');
is(scalar(@{ $first->{'reaped'} || [] }), 2, 'both reaped rows are reported');
my %kinds = map { ($_->{'kind'} // '') => 1 } @{ $first->{'reaped'} || [] };
ok($kinds{'team'} && $kinds{'peasant'}, 'the reaped report names team and peasant');

my $r = roster('web1');
is($r->{'assignments'}{$corr_lost}{'state'}, 'queued', 'expired assignment requeued');
cmp_ok($r->{'assignments'}{$corr_lost}{'attempts'}, '>=', 2, 'requeue bumped attempts');
ok(!$r->{'assignments'}{$corr_lost}{'lease_until'}, 'requeued assignment has no lease');
is($r->{'members'}{'worker-lost'}{'status'}, 'lost', 'lost worker marked lost');
ok(!$r->{'members'}{'worker-stale'}, 'stale member is off the roster after the sweep');
my $live = $r->{'assignments'}{$corr_live};
is($live->{'attempts'}, 1, 'live assignment was not requeued');
ok(!$live->{'lease_until'} || $live->{'lease_until'} > $now, 'live assignment still leased');
isnt($r->{'members'}{'worker-live'}{'status'}, 'lost', 'live worker status untouched');

my ($lin) = subs::agent_team_receive($common, 'web1', 'lead-s12');
my @notes = grep {
	($_->{'type'} // '') eq 'error' && (($_->{'correlation_id'} // '') eq $corr_lost)
} @{ $lin || [] };
is(scalar(@notes), 1, 'leader got one high note for the lost assignment');
ok(subs::claim_message_is_piggyback($notes[0]), 'the lost-worker note is high/piggyback') if @notes;
ok(!subs::agent_peasant_load($common, 'peasant-old'), 'expired idle peasant left the pool');
ok(subs::agent_peasant_load($common, 'peasant-new'), 'fresh idle peasant stays in the pool');

# ---- throttle: the 5s watcher does not scan every tick ----------------------
my ($p_old2) = subs::agent_peasant_register($common, agent => 'peasant-old-2', ttl => 60);
my $old2 = subs::agent_peasant_load($common, 'peasant-old-2');
$old2->{'parked_at'} = time() - 4000;
$old2->{'lease_until'} = time() - 100;
subs::agent_peasant_write($common, $old2);

my $second = subs::agent_peasant_lifecycle_tick($common,
	now => $now + 10, state_path => $state, agent => 'watch');
ok($second->{'throttled'}, 'a sweep inside the interval is throttled');
is($second->{'teams'}, 0, 'throttled sweep reaps no team assignment');
is($second->{'peasants'}, 0, 'throttled sweep reaps no peasant');
ok(subs::agent_peasant_load($common, 'peasant-old-2'), 'throttled sweep left the expired peasant parked');

my $third = subs::agent_peasant_lifecycle_tick($common,
	now => $now + 61, state_path => $state, agent => 'watch');
ok(!$third->{'throttled'}, 'sweep after the interval runs');
is($third->{'peasants'}, 1, 'the later sweep reaps the expired peasant');
ok(!subs::agent_peasant_load($common, 'peasant-old-2'), 'peasant-old-2 is gone after the later sweep');
ok(subs::agent_peasant_load($common, 'peasant-new'), 'the fresh peasant is still parked');

# ---- a failing reaper is reported, not thrown -------------------------------
my $bad = subs::agent_peasant_lifecycle_tick($common,
	now => $now + 200, state_path => $state,
	reap_teams => sub { die "team boom\n" },
	reap_peasants => sub { return ([], '') },
	retire_stale => sub { return ([], '') });
is($bad->{'ok'}, 0, 'a failing reaper marks the sweep not ok');
like($bad->{'error'} // '', qr/team boom/, 'the reaper failure is reported');
is($bad->{'peasants'}, 0, 'the other reaper still ran');

# ---- wiring and pins --------------------------------------------------------
my $util = read_file("$root/perl/utility_jobs.pl");
like($util, qr/intelligence_claim_watch_tick\(\)/, 'the claim-board watcher keeps the board tick');
like($util, qr/coding_team_wake_tick\(\)/, 'the claim-board watcher keeps the idle wake tick');
like($util, qr/agent_peasant_lifecycle_tick\(\)/, 'the claim-board watcher calls the lifecycle sweep');
my $peas = read_file("$root/lib/JawnOS/Domain/Peasantry.pm");
like($peas, qr/sub agent_peasant_lifecycle_tick\b/, 'Peasantry.pm defines the lifecycle tick');
my $loader = read_file("$root/lib/JawnOS/Domain/Loader.pm");
like($loader, qr/agent_peasant_lifecycle_tick/, 'Loader maps the lifecycle tick');
like($loader, qr/JawnOS::Domain::Peasantry.*agent_peasant_lifecycle_tick|agent_peasant_lifecycle_tick.*JawnOS::Domain::Peasantry/s,
	'the lifecycle tick is mapped to Peasantry.pm');

# ---- auto-park: live unteamed claim agents join the peasantry -------------
{
	my $t = time();
	my $board = "$common/agent-claims";
	my $state_auto = "$common/lifecycle_autopark.json";

	my $write_claim = sub {
		my ($id, $agent, $pulse, $lease) = @_;
		$lease //= 3600;
		require JSON::PP;
		my $path = "$board/$id.json";
		open(my $fh, '>', $path) or die "claim $id: $!";
		print $fh JSON::PP::encode_json({
			id => $id, agent => $agent, task => 'auto-test', phase => 'working',
			lease_ttl => $lease, pulse => $pulse, updated => $pulse, started => $pulse,
		});
		close $fh;
	};

	# live unteamed worker, a worker already on team web1, and a dead pulse
	$write_claim->('91000001', 'park-live',   $t, 3600);
	$write_claim->('91000002', 'worker-live', $t, 3600);
	$write_claim->('91000003', 'park-stale',  $t - 7200, 3600);

	my $auto = subs::agent_peasant_lifecycle_tick($common,
		now => $t, state_path => $state_auto, agent => 'watch');
	ok(ref $auto eq 'HASH' && $auto->{'ok'}, 'auto-park sweep ok')
		or diag(($auto && $auto->{'error'}) // 'no answer');

	ok(subs::agent_peasant_load($common, 'park-live'),
		'a live unteamed claim agent is auto-parked in the peasantry');
	ok(!subs::agent_peasant_load($common, 'worker-live'),
		'an agent already on a team is not parked as a peasant');
	ok(!subs::agent_peasant_load($common, 'park-stale'),
		'a stale claim agent is not auto-parked');
	is($auto->{'parked_count'}, 1, 'exactly one unteamed live agent was parked');

	# idempotent: a later sweep refreshes the same peasant, no duplicate file
	my $auto2 = subs::agent_peasant_lifecycle_tick($common,
		now => $t + 61, state_path => $state_auto, agent => 'watch');
	ok($auto2 && !$auto2->{'throttled'}, 'the later auto-park sweep runs');
	is($auto2->{'parked_count'}, 1, 'the refresh sweep reports the same parked worker');
	my ($rows) = subs::agent_peasant_list($common, agent => 'park-live');
	$rows = [] unless ref $rows eq 'ARRAY';
	is(scalar(@$rows), 1, 'auto-park is idempotent: one peasant record per agent');
}

done_testing();

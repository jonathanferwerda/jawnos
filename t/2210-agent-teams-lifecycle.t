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
require JawnOS::Domain::AgentTeamsAssign;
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
	like($peas, qr/agent_team_job_watch_tick/, 'the lifecycle tick calls the team job watch');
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

# ---- roadmap auto-team: an idle peasant slicing a >3-slice roadmap --------
{
	my $t = time();
	require JSON::PP;
	my $board = "$common/agent-claims";
	my $jdir = "$board/jobs";
	make_path($jdir);
	my $write_job = sub {
		my ($id, %f) = @_;
		open(my $fh, '>', "$jdir/$id.json") or die "job $id: $!";
		print $fh JSON::PP::encode_json({ id => $id, status => 'open', labels => [], paths => [], %f });
		close $fh;
	};
	my $write_claim_job = sub {
		my ($id, $agent, $jid, $pulse) = @_;
		open(my $fh, '>', "$board/$id.json") or die "claim $id: $!";
		print $fh JSON::PP::encode_json({
			id => $id, agent => $agent, task => 'roadmap-auto-team', phase => 'working',
			lease_ttl => 3600, pulse => $pulse, updated => $pulse, started => $pulse,
			job_id => $jid,
		});
		close $fh;
	};
	my $team_for_root = sub {
		my ($root) = @_;
		my ($teams) = subs::agent_team_list($common);
		$teams = [] unless ref $teams eq 'ARRAY';
		my @hit = grep { ($_->{'root_job'} // '') eq $root } @$teams;
		return @hit;
	};

	# A roadmap with four direct slices and one with three.
	$write_job->('92000001', title => 'Big roadmap', task => 'big-roadmap', labels => ['roadmap']);
	for my $i (1..4) {
		$write_job->(sprintf('920000%02d', 10 + $i), title => "Big slice $i",
			task => "big-roadmap-slice-$i", labels => ['slice'], parent_id => '92000001');
	}
	$write_job->('92000002', title => 'Small roadmap', task => 'small-roadmap', labels => ['roadmap']);
	for my $i (1..3) {
		$write_job->(sprintf('920000%02d', 20 + $i), title => "Small slice $i",
			task => "small-roadmap-slice-$i", labels => ['slice'], parent_id => '92000002');
	}

	# Registering a live-claim worker on a slice of the four-slice roadmap
	# creates one team for the roadmap led by that first worker.
	$write_claim_job->('91000010', 'park-roadmap', '92000011', $t);
	my ($p_big, $pe_big) = subs::agent_peasant_register($common, agent => 'park-roadmap', ttl => 1800);
	ok(ref $p_big eq 'HASH' && !$pe_big, 'the roadmap worker parks in the peasantry') or diag($pe_big // '');
	my @big_team = $team_for_root->('92000001');
	is(scalar(@big_team), 1, 'one team is auto-created for the four-slice roadmap');
	my ($bt) = @big_team ? subs::agent_team_load($common, $big_team[0]{'id'}) : (undef);
	ok(ref $bt eq 'HASH', 'the auto team loads');
	is($bt->{'root_job'}, '92000001', 'the auto team carries the roadmap root job');
	is($bt->{'task'}, 'big-roadmap', 'the auto team carries the roadmap task');
	is(($bt->{'leader'} // ''), 'park-roadmap', 'the first idle worker becomes the team leader');
	my $bm = $bt->{'members'}{'park-roadmap'};
	ok(ref $bm eq 'HASH', 'the first worker is on the roster');
	is(($bm->{'role'} // ''), 'leader', 'the first worker has the leader role');
	is(($bt->{'created_by'} // ''), '', 'the auto team records no creator agent');
	my $p_big_rec = subs::agent_peasant_load($common, 'park-roadmap') || {};
	is(($p_big_rec->{'status'} // ''), 'busy', 'the worker left the idle pool for its team');
	is(($p_big_rec->{'team_id'} // ''), ($bt->{'id'} // ''), 'the peasant record points at its team');
	unlike($bt->{'id'}, qr/^\d+$/, 'the auto-created team gets a name, not a number');
	ok((grep { $_ eq $bt->{'id'} } subs::agent_team_name_pool()), 'the auto team id comes from the 200-name pool');

	# A second ensure and a later sweep neither duplicate the team.
	my ($again) = subs::agent_peasant_ensure_roadmap_team($common, 'park-roadmap', now => $t);
	is(($again || {})->{'created'}, 0, 'a second ensure creates no second team');

	# A later idle worker on the same roadmap joins the existing team as a worker.
	$write_claim_job->('91000017', 'park-second', '92000012', $t);
	my ($p_second, $pe_second) = subs::agent_peasant_register($common, agent => 'park-second', ttl => 1800);
	ok(ref $p_second eq 'HASH' && !$pe_second, 'the second roadmap worker parks') or diag($pe_second // '');
	my @big_after = $team_for_root->('92000001');
	is(scalar(@big_after), 1, 'the second worker reuses the roadmap team');
	my ($bt2) = @big_after ? subs::agent_team_load($common, $big_after[0]{'id'}) : (undef);
	is(($bt2->{'leader'} // ''), 'park-roadmap', 'the first worker stays the team leader');
	my $bm2 = ref $bt2 eq 'HASH' ? $bt2->{'members'}{'park-second'} : undef;
	ok(ref $bm2 eq 'HASH', 'the second worker is on the roster');
	is(($bm2->{'role'} // ''), 'worker', 'the second worker joins as a worker');
	is(((subs::agent_peasant_load($common, 'park-second') || {})->{'team_id'} // ''), ($bt2->{'id'} // ''),
		'the second worker points at the team');
	my ($lead_in) = @big_after ? subs::agent_team_receive($common, $big_after[0]{'id'}, 'park-roadmap') : ([]);
	my @joins = grep { ($_->{'type'} // '') eq 'join' && (($_->{'text'} // '') =~ /park-second/) } @{ $lead_in || [] };
	ok(scalar(@joins) >= 1, 'the leader gets a join note for the second roadmap worker');
	my $sweep_state = "$common/lifecycle_roadmap_team.json";
	my $sweep = subs::agent_peasant_lifecycle_tick($common,
		now => $t + 2, state_path => $sweep_state, agent => 'watch');
	ok(ref $sweep eq 'HASH' && $sweep->{'ok'}, 'the roadmap auto-team sweep is ok')
		or diag(($sweep && $sweep->{'error'}) // 'no answer');
	is(scalar($team_for_root->('92000001')), 1, 'the sweep did not duplicate the roadmap team');
	is($sweep->{'teams_created_count'}, 0, 'the sweep reports no new team for a roadmap that already has one');

	# A roadmap with only three slices does not get a team.
	$write_claim_job->('91000011', 'park-small', '92000021', $t);
	my ($p_small, $pe_small) = subs::agent_peasant_register($common, agent => 'park-small', ttl => 1800);
	ok(ref $p_small eq 'HASH' && !$pe_small, 'the three-slice roadmap worker parks') or diag($pe_small // '');
	is(scalar($team_for_root->('92000002')), 0, 'a three-slice roadmap does not get an auto team');

	# A team whose root_job is a sibling slice resolves to the same roadmap root.
	$write_job->('92000003', title => 'Sibling roadmap', task => 'sibling-roadmap', labels => ['roadmap']);
	for my $i (1..4) {
		$write_job->(sprintf('920000%02d', 30 + $i), title => "Sibling slice $i",
			task => "sibling-roadmap-slice-$i", labels => ['slice'], parent_id => '92000003');
	}
	my ($sib, $serr) = subs::agent_team_create($common, id => 'sibling-team', root_job => '92000032');
	ok(ref $sib eq 'HASH' && !$serr, 'a sibling-slice team is created') or diag($serr // '');
	$write_claim_job->('91000012', 'park-sibling', '92000031', $t);
	subs::agent_peasant_register($common, agent => 'park-sibling', ttl => 1800);
	is(scalar($team_for_root->('92000003')), 0, 'a sibling-slice team counts as associated with the roadmap');
	my ($sib_after) = subs::agent_team_load($common, 'sibling-team');
	is(($sib_after->{'leader'} // ''), 'park-sibling', 'the first idle worker leads an existing empty roadmap team');

	# A team with the roadmap slice's task also counts as associated.
	$write_job->('92000004', title => 'Task roadmap', task => 'task-roadmap', labels => ['roadmap']);
	for my $i (1..4) {
		$write_job->(sprintf('920000%02d', 40 + $i), title => "Task slice $i",
			task => "task-roadmap-slice-$i", labels => ['slice'], parent_id => '92000004');
	}
	my ($task_team, $terr) = subs::agent_team_create($common, id => 'task-team', task => 'task-roadmap-slice-1');
	ok(ref $task_team eq 'HASH' && !$terr, 'a task-matched team is created') or diag($terr // '');
	$write_claim_job->('91000013', 'park-task', '92000041', $t);
	subs::agent_peasant_register($common, agent => 'park-task', ttl => 1800);
	is(scalar($team_for_root->('92000004')), 0, 'a team with the slice task counts as associated');
	my ($task_after) = subs::agent_team_load($common, 'task-team');
	is(($task_after->{'leader'} // ''), 'park-task', 'the first idle worker leads a task-matched empty team');

	# An existing team already assigned the roadmap job is reused instead of a new one.
	$write_job->('92000008', title => 'Jawnql database engine', task => 'jawnql', labels => ['roadmap', 'database']);
	for my $i (1..4) {
		$write_job->(sprintf('920000%02d', 80 + $i), title => "Jawnql slice $i",
			task => "jawnql-slice-$i", labels => ['slice'], parent_id => '92000008');
	}
	my ($db_team, $db_terr) = subs::agent_team_create($common, id => 'db', leader => 'db-lead');
	ok(ref $db_team eq 'HASH', 'an existing db team is created') or diag($db_terr // '');
	my ($db_rec) = subs::agent_team_load($common, 'db');
	$db_rec->{'assignments'} = { 'jawnql-roadmap' => {
		corr => 'jawnql-roadmap', state => 'queued', job => '92000081', worker => undef,
		created_at => $t, updated_at => $t,
	} };
	subs::agent_team_save($common, $db_rec);
	$write_claim_job->('91000019', 'park-db', '92000081', $t);
	subs::agent_peasant_register($common, agent => 'park-db', ttl => 1800);
	is(scalar($team_for_root->('92000008')), 0, 'an existing team assigned the roadmap job is reused, not duplicated');
	my ($db_after) = subs::agent_team_load($common, 'db');
	is(($db_after->{'leader'} // ''), 'db-lead', 'the existing db team keeps its leader');
	ok($db_after->{'members'}{'park-db'}, 'the idle worker joins the existing db team');

	# A team whose id names the roadmap's work is reused by word match too.
	$write_job->('92000009', title => 'Database tools', task => 'tools-roadmap', labels => ['roadmap', 'database']);
	for my $i (1..4) {
		$write_job->(sprintf('920000%02d', 90 + $i), title => "Tools slice $i",
			task => "tools-roadmap-slice-$i", labels => ['slice'], parent_id => '92000009');
	}
	my ($word_team, $word_terr) = subs::agent_team_create($common, id => 'database-wizards');
	ok(ref $word_team eq 'HASH', 'a database-wizards team is created') or diag($word_terr // '');
	$write_claim_job->('91000020', 'park-word', '92000091', $t);
	subs::agent_peasant_register($common, agent => 'park-word', ttl => 1800);
	is(scalar($team_for_root->('92000009')), 0, 'a team whose id names the work is reused by word match');
	my ($word_after) = subs::agent_team_load($common, 'database-wizards');
	is(($word_after->{'leader'} // ''), 'park-word', 'the first idle worker leads the empty matching team');

	# A claim on the roadmap root itself is not a slice.
	$write_job->('92000005', title => 'Root-claimee roadmap', task => 'root-roadmap', labels => ['roadmap']);
	for my $i (1..4) {
		$write_job->(sprintf('920000%02d', 50 + $i), title => "Root slice $i",
			task => "root-roadmap-slice-$i", labels => ['slice'], parent_id => '92000005');
	}
	$write_claim_job->('91000014', 'park-root', '92000005', $t);
	subs::agent_peasant_register($common, agent => 'park-root', ttl => 1800);
	is(scalar($team_for_root->('92000005')), 0, 'a claim on the roadmap root does not trigger an auto team');

	# A busy peasant is not idle in the pool, so no team is created.
	$write_job->('92000006', title => 'Busy roadmap', task => 'busy-roadmap', labels => ['roadmap']);
	for my $i (1..4) {
		$write_job->(sprintf('920000%02d', 60 + $i), title => "Busy slice $i",
			task => "busy-roadmap-slice-$i", labels => ['slice'], parent_id => '92000006');
	}
	$write_claim_job->('91000015', 'park-busy', '92000061', $t);
	subs::agent_peasant_register($common, agent => 'park-busy', ttl => 1800, no_roadmap_team => 1);
	my $busy_rec = subs::agent_peasant_load($common, 'park-busy');
	$busy_rec->{'status'} = 'busy';
	subs::agent_peasant_write($common, $busy_rec);
	my ($busy_res) = subs::agent_peasant_ensure_roadmap_team($common, 'park-busy', now => $t);
	is(($busy_res || {})->{'created'}, 0, 'a busy peasant does not get an auto team');
	is(scalar($team_for_root->('92000006')), 0, 'the busy roadmap has no auto team');

	# The lifecycle sweep creates and reports the team for a worker parked before
	# its claim appeared.
	$write_job->('92000007', title => 'Sweep roadmap', task => 'sweep-roadmap', labels => ['roadmap']);
	for my $i (1..4) {
		$write_job->(sprintf('920000%02d', 70 + $i), title => "Sweep slice $i",
			task => "sweep-roadmap-slice-$i", labels => ['slice'], parent_id => '92000007');
	}
	subs::agent_peasant_register($common, agent => 'park-sweep', ttl => 1800);
	$write_claim_job->('91000016', 'park-sweep', '92000071', $t);
	my $sweep2 = subs::agent_peasant_lifecycle_tick($common,
		now => $t + 120, state_path => $sweep_state, agent => 'watch');
	ok(ref $sweep2 eq 'HASH' && $sweep2->{'ok'}, 'the later sweep is ok')
		or diag(($sweep2 && $sweep2->{'error'}) // 'no answer');
	is($sweep2->{'teams_created_count'}, 1, 'the sweep creates one roadmap team');
	my ($row) = grep { ($_->{'agent'} // '') eq 'park-sweep' } @{ $sweep2->{'teams_created'} || [] };
	ok($row && ($row->{'roadmap'} // '') eq '92000007', 'the created row names the roadmap');
	ok($row && ($row->{'slice'} // '') eq '92000071', 'the created row names the slice');
	is(scalar($team_for_root->('92000007')), 1, 'the sweep roadmap now has its team');
	my @sweep_team = $team_for_root->('92000007');
	my ($swr) = @sweep_team ? subs::agent_team_load($common, $sweep_team[0]{'id'}) : (undef);
	is(($swr->{'leader'} // ''), 'park-sweep', 'the sweep worker becomes the new team leader');

	# An automatic roadmap join only joins the roster: the worker is already on
	# its own claim, so a queued job on the team is not picked up.
	subs::agent_team_queue_job($common, $bt2->{'id'}, '92000013');
	$write_claim_job->('91000018', 'park-third', '92000013', $t);
	subs::agent_peasant_register($common, agent => 'park-third', ttl => 1800);
	my ($bq) = subs::agent_team_queue_list($common, $bt2->{'id'});
	is(($bq->[0]{state} // ''), 'queued', 'an automatic peasant join leaves the queued job waiting');
	my ($bt3) = subs::agent_team_load($common, $bt2->{'id'});
	my @third_as = grep { ref $_ eq 'HASH' && ($_->{'worker'} // '') eq 'park-third' } values %{ $bt3->{'assignments'} || {} };
	is(scalar(@third_as), 0, 'an automatic peasant join creates no assignment for the queued job');
	is(($bt3->{'members'}{'park-third'}{'role'} // ''), 'worker', 'the automatic worker joins the roster');
}

done_testing();

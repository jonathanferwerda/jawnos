#!/usr/bin/perl
# tests-for: lib/JawnOS/Domain/AgentTeams.pm scripts/agent_teams.pl
# covers:    Slice 1 agent teams (board job 00000032, epic 00000031,
#            docs/agent-teams.md): named roster, team addressing that reaches
#            exactly the right members, correlated assign/ack/result mailboxes,
#            assignment state, leadership transfer, and compatibility of the
#            additive team message fields with the existing ClaimMessages rules.

use strict;
use warnings;

use Cwd qw(abs_path);
use File::Path qw(make_path);
use File::Temp qw(tempdir);
use FindBin;
use JSON::PP ();
use Test::More;

my $root = abs_path("$FindBin::Bin/..");
require "$root/lib/JawnOS/Domain/AgentTeams.pm";
require "$root/lib/JawnOS/Domain/ClaimMessages.pm";

my $JSON = JSON::PP->new->utf8->canonical;

my $dir = tempdir(CLEANUP => 1);
my $common = $dir;
make_path("$dir/agent-claims");

# ---- addressing -------------------------------------------------------------
my $p = subs::agent_team_address_parse('team:00000001');
is($p->{kind}, 'team', 'team:ID parses as a team address');
is($p->{team}, '00000001', 'team id extracted');
my $pm = subs::agent_team_address_parse('team:00000001/worker-1');
is($pm->{kind}, 'member', 'team:ID/agent parses as a member address');
is($pm->{agent}, 'worker-1', 'member agent extracted');
is(subs::agent_team_address_parse('leader')->{kind}, 'leader', 'leader address');
is(subs::agent_team_address_parse('all')->{kind}, 'all', 'all address');
is(subs::agent_team_address_parse('worker-9')->{kind}, 'direct', 'bare agent is a direct address');

# ---- create + roster --------------------------------------------------------
my ($r, $err) = subs::agent_team_create($common,
	leader => 'lead-1', root_job => '00000032', task => 'agent-teams-slice-1', agent => 'lead-1');
ok(!$err, 'team created') or diag("err=$err");
my $id = $r->{id};
ok($id, 'team has an id');
unlike($id, qr/^\d+$/, 'a team created without an id gets a name, not a number');
ok((grep { $_ eq $id } subs::agent_team_name_pool()), 'the auto-named team id comes from the 200-name pool');
is($r->{leader}, 'lead-1', 'creator is leader');
is($r->{members}{'lead-1'}{role}, 'leader', 'lead-1 rostered as leader');
is($r->{root_job}, '00000032', 'root job linked');

my ($r1, $e1) = subs::agent_team_add_member($common, $id, 'worker-1', role => 'worker');
ok(!$e1, 'worker-1 added');
my ($r2, $e2) = subs::agent_team_add_member($common, $id, 'worker-2', role => 'worker');
ok(!$e2, 'worker-2 added');
is(scalar(keys %{ $r2->{members} }), 3, 'three members');

# recipients: team address reaches every member except the sender.
my $addr_team = { kind => 'team', team => $id };
my @team_all = subs::agent_team_recipients($addr_team, $r2, 'lead-1');
my @team_recv = sort @team_all;
is_deeply(\@team_recv, ['worker-1', 'worker-2'], 'team address reaches the two workers, not sender/leader');
my $addr_mem = { kind => 'member', team => $id, agent => 'worker-1' };
my @one = subs::agent_team_recipients($addr_mem, $r2, 'lead-1');
is_deeply(\@one, ['worker-1'], 'member address resolves to exactly that worker');
my $addr_lead = { kind => 'leader' };
my @lead_recv = subs::agent_team_recipients($addr_lead, $r2, 'worker-1');
is_deeply(\@lead_recv, ['lead-1'], 'leader address resolves to the leader');
my @lead_self = subs::agent_team_recipients($addr_lead, $r2, 'lead-1');
is_deeply(\@lead_self, ['lead-1'], 'a leader addressing the leader still reaches the leader');

# A roster that records the leader by human name while the leader's thread id
# is scoped (the promo-video/Eva stranding): leader mail must resolve to the
# scoped member id, because the mail consumers exact-match to_agents and a
# bare name never matches 'mcp:zed/<scope>'.
my $r_named = {
	id      => 'named-leader-team',
	leader  => 'Eva',
	members => {
		'mcp:zed/eva-scope' => { name => 'Eva', role => 'leader', status => 'ready' },
		'worker-1'          => { name => 'Worker One', role => 'worker', status => 'ready' },
	},
};
my @named_lead = subs::agent_team_recipients($addr_lead, $r_named, 'worker-1');
is_deeply(\@named_lead, ['mcp:zed/eva-scope'], 'name-recorded leader resolves to the scoped member id');
my @named_member_lead = subs::agent_team_recipients(
	{ kind => 'member', team => 'named-leader-team', agent => 'leader' }, $r_named, 'worker-1');
is_deeply(\@named_member_lead, ['mcp:zed/eva-scope'], 'team:<id>/leader also resolves the name-recorded leader');

# ---- correlated assign to one worker ----------------------------------------
my ($assign, $ae) = subs::agent_team_send($common, $id, 'lead-1', "team:$id/worker-1",
	'do the roster slice', type => 'assign', priority => 'high');
ok(!$ae, 'assign sent') or diag("ae=$ae");
my $corr = $assign->{correlation_id};
ok($corr, 'assign got a correlation id');
is($assign->{team_id}, $id, 'message carries team_id');
is($assign->{type}, 'assign', 'type assign');
is_deeply($assign->{to_agents}, ['worker-1'], 'assign addressed to worker-1 only');
my ($rBusy) = subs::agent_team_load($common, $id);
is($rBusy->{members}{'worker-1'}{status}, 'busy', 'worker-1 marked busy');

my ($w1in) = subs::agent_team_receive($common, $id, 'worker-1');
is(ref($w1in), 'ARRAY', 'receive returns an arrayref');
is(scalar(@$w1in), 1, 'worker-1 mailbox has the assign');
is($w1in->[0]{id}, $assign->{id}, 'mailbox message is the assign');

my ($w2in) = subs::agent_team_receive($common, $id, 'worker-2');
is(scalar(@$w2in), 0, 'worker-2 does NOT receive a message addressed to worker-1');

my ($leadSent) = subs::agent_team_receive($common, $id, 'lead-1');
is(scalar(@$leadSent), 0, 'sender does not receive its own sent message');

# ---- ack then result, correlation + assignment state ------------------------
my ($ack, $acke) = subs::agent_team_send($common, $id, 'worker-1', 'leader',
	'ack, starting', type => 'ack', correlation_id => $corr, reply_to => $corr);
ok(!$acke, 'ack sent') or diag("acke=$acke");
is_deeply($ack->{to_agents}, ['lead-1'], 'ack routed to leader');

my ($rA) = subs::agent_team_load($common, $id);
is($rA->{assignments}{$corr}{state}, 'acked', 'assignment queued -> acked');

my ($result, $rese) = subs::agent_team_send($common, $id, 'worker-1', 'leader',
	'roster + mailboxes done', type => 'result', correlation_id => $corr);
ok(!$rese, 'result sent') or diag("rese=$rese");

my ($rB) = subs::agent_team_load($common, $id);
is($rB->{assignments}{$corr}{state}, 'replied', 'assignment acked -> replied');
is($rB->{assignments}{$corr}{result_message_id}, $result->{id}, 'result message linked');
is($rB->{members}{'worker-1'}{status}, 'done', 'worker-1 done after result');

my ($leadIn) = subs::agent_team_receive($common, $id, 'lead-1');
is(scalar(@$leadIn), 2, 'leader mailbox has ack + result');
my @types = sort map { $_->{type} } @$leadIn;
is_deeply(\@types, ['ack', 'result'], 'leader sees ack and result');

# ---- validation --------------------------------------------------------------
my ($ok1, $ve1) = subs::agent_team_message_validate(
	{ from => 'a', to => 'leader', type => 'result', team_id => $id });
ok(!$ok1 && $ve1 =~ /correlation/, 'result without correlation is rejected');
my ($ok2, $ve2) = subs::agent_team_message_validate(
	{ from => 'a', to => 'leader', type => 'bogus', team_id => $id, correlation_id => 'x' });
ok(!$ok2 && $ve2 =~ /unknown team message type/, 'unknown type rejected');
my ($ok3, $ve3) = subs::agent_team_message_validate(
	{ from => 'a', to => 'leader', type => 'heartbeat' });
ok(!$ok3 && $ve3 =~ /team_id/, 'team_id required');

is(subs::agent_team_assignment_transition('queued', 'ack'), 'acked', 'state machine queued->acked');
is(subs::agent_team_assignment_transition('acked', 'result'), 'replied', 'acked->replied');
is(subs::agent_team_assignment_transition('replied', 'ack'), 'replied', 'replied is terminal-ish');

# ---- the leader seat drops when the leader leaves ----------------------------
my ($rW2, $nW2) = subs::agent_team_remove_member($common, $id, 'worker-2');
is($rW2->{leader}, 'lead-1', 'removing a worker does not change leader');
my ($rL, $notice) = subs::agent_team_remove_member($common, $id, 'lead-1');
ok($rL, 'leader removed');
is($rL->{leader}, '', 'the leader seat drops when the leader leaves');
is($rL->{members}{'worker-1'}{role}, 'worker', 'the remaining member keeps the worker role');
like($notice, qr/leader seat dropped/, 'drop notice');

# ---- persistence + on-disk shape --------------------------------------------
my ($rC) = subs::agent_team_load($common, $id);
is($rC->{assignments}{$corr}{state}, 'replied', 'state persists after reload');
my $mdir = "$dir/agent-claims/messages";
opendir(my $dh, $mdir) or die "no messages dir";
my @files = grep { /^\d+\.json$/ } readdir($dh);
closedir $dh;
ok(scalar(@files) >= 3, 'messages persisted to disk');
my $first = subs::agent_team_read_json("$mdir/$assign->{id}.json");
is($first->{team_id}, $id, 'on-disk message has team_id');
is($first->{correlation_id}, $corr, 'on-disk message has correlation id');
is($first->{type}, 'assign', 'on-disk type');
like($first->{warranty}, qr/^\d+$/, 'on-disk message carries a warranty');
cmp_ok($first->{warranty}, '>', $first->{time}, 'the warranty is ahead of the write time');

# ---- compatibility with the existing ClaimMessages rules --------------------
my $hm = { priority => 'high', from => 'lead-1', to => "team:$id/worker-1",
	to_agents => ['worker-1'], team_id => $id, type => 'assign', correlation_id => $corr };
ok(subs::claim_message_is_piggyback($hm), 'a high team assign piggybacks');
ok(subs::claim_message_matches_agent($hm, 'worker-1'), 'ClaimMessages matches the target worker');
ok(!subs::claim_message_matches_agent($hm, 'worker-2'), 'ClaimMessages does not match a non-recipient');

# ---- named create, self join, roster wait ------------------------------------
{
	my ($nr, $nerr) = subs::agent_team_create($common, id => 'web', leader => 'lead-web', task => 'web');
	ok(!$nerr && ref $nr eq 'HASH', 'a named team is created with an explicit id') or diag($nerr // '');
	is($nr->{'id'}, 'web', 'the named team carries its id');
	my ($dup, $derr) = subs::agent_team_create($common, id => 'web', leader => 'other');
	ok(!$dup && $derr && $derr =~ /already exists/, 'a duplicate named team is refused by default');
	my ($reuse, $rerr) = subs::agent_team_create($common, id => 'web', leader => 'new-lead', if_missing => 1);
	ok(!$rerr && ref $reuse eq 'HASH', 'if_missing reuses the existing team') or diag($rerr // '');
	is($reuse->{'leader'}, 'lead-web', 'if_missing keeps the existing leader');
	ok($reuse->{'reused'}, 'the reused roster says it was reused');

	my $listed = subs::agent_team_list($common);
	my ($web) = grep { ($_->{'id'} // '') eq 'web' } @$listed;
	ok($web && ($web->{'leader'} // '') eq 'lead-web', 'the named team appears in the team list');

	my ($j1, $je1) = subs::agent_team_join($common, 'web', 'helper-1', host => 'box');
	ok(!$je1 && $j1->{'added'} && !$j1->{'already'}, 'a helper joins by itself') or diag($je1 // '');
	my $jnote = $j1->{'notified'};
	ok($jnote && ($jnote->{'type'} // '') eq 'join' && ($jnote->{'priority'} // '') eq 'high', 'join posts one high join note');
	is_deeply($jnote->{'to_agents'}, ['lead-web'], 'the join note reaches the leader');
	like($jnote->{'text'}, qr/helper-1 joined/, 'the join note names the helper');
	my ($j1b, $je1b) = subs::agent_team_join($common, 'web', 'helper-1', host => 'box');
	ok(!$je1b && $j1b->{'already'} && !$j1b->{'added'}, 'a second join is idempotent');
	ok(!$j1b->{'notified'}, 'a second join sends no second note');
	my ($j2, $je2) = subs::agent_team_join($common, 'web', 'helper-2', host => 'box');
	ok(!$je2 && $j2->{'added'}, 'a second helper joins');
	my ($jn, $jnerr) = subs::agent_team_join($common, 'no-such-team', 'helper-3');
	ok(!$jn && $jnerr =~ /no team no-such-team/, 'joining a missing team is refused');

	# One worker belongs to one team; one leader may lead many teams: add and
	# join refuse a second membership, while a leader of one team may lead
	# another (set_leader) and a worker of one team still cannot lead another.
	my $sc = tempdir(CLEANUP => 1);
	make_path("$sc/agent-claims");
	subs::agent_team_create($sc, id => 'alpha', leader => 'alpha-lead');
	subs::agent_team_create($sc, id => 'beta', leader => 'beta-lead');
	my ($am, $ame) = subs::agent_team_add_member($sc, 'alpha', 'multi-1');
	ok(!$ame, 'multi-1 added to alpha') or diag($ame // '');
	my ($am2, $ame2) = subs::agent_team_add_member($sc, 'beta', 'multi-1');
	ok(!$am2 && $ame2 && $ame2 =~ /already on team alpha/, 'adding an agent to a second team is refused');
	my ($mj, $mje) = subs::agent_team_join($sc, 'beta', 'multi-1');
	ok(!$mj && $mje && $mje =~ /already on team alpha/, 'joining a second team is refused');
	my ($ml, $mle) = subs::agent_team_set_leader($sc, 'beta', 'multi-1');
	ok(!$ml && $mle && $mle =~ /already on team alpha/, 'leading a second team is refused');
	my ($mj2, $mj2e) = subs::agent_team_join($sc, 'alpha', 'multi-2');
	ok(!$mj2e, 'multi-2 joins alpha') or diag($mj2e // '');
	my ($ml2, $ml2e) = subs::agent_team_set_leader($sc, 'beta', 'multi-2');
	ok(!$ml2 && $ml2e && $ml2e =~ /already on team alpha/, 'a worker of one team cannot lead another');

	# One leader may lead many teams: the leader of alpha takes the lead of beta
	# as well, and alpha keeps its leader seat.
	my ($ml3, $ml3e) = subs::agent_team_set_leader($sc, 'beta', 'alpha-lead');
	ok(!$ml3e, 'the leader of one team may lead another (one leader, many teams)') or diag($ml3e // '');
	my ($ar_l) = subs::agent_team_load($sc, 'alpha');
	my ($br_l) = subs::agent_team_load($sc, 'beta');
	is($ar_l->{'leader'}, 'alpha-lead', 'alpha keeps its leader seat');
	is($br_l->{'leader'}, 'alpha-lead', 'beta takes the same leader');
	is($br_l->{'members'}{'alpha-lead'}{'role'}, 'leader', 'the second team adds the leader member');
	my ($am3, $ame3) = subs::agent_team_add_member($sc, 'alpha', 'beta-lead');
	ok(!$am3 && $ame3 && $ame3 =~ /already on team beta/, 'a leader of one team is not added as another team worker');

	# A team:<id>/<agent> address for a worker who left the roster (a
	# completed slice returns workers to the peasantry) fails fast instead of
	# queuing an assignment with worker null.
	my ($rm, $rme) = subs::agent_team_remove_member($sc, 'alpha', 'multi-1');
	ok(!$rme, 'multi-1 removed from alpha');
	my ($sm, $sme) = subs::agent_team_send($sc, 'alpha', 'alpha-lead', 'team:alpha/multi-1',
		'do the slice', type => 'assign');
	ok(!$sm && $sme && $sme =~ /not a member/, 'assign to a former member fails fast') or diag($sme // '');
	my ($aroster) = subs::agent_team_load($sc, 'alpha');
	is(scalar(keys %{ $aroster->{assignments} || {} }), 0, 'no assignment queued for a non-member');

	my ($w0, $we0) = subs::agent_team_wait_members($common, 'web', 'lead-web', 3, 0);
	ok(!$we0 && $w0, 'wait_members answers immediately at timeout 0') or diag($we0 // '');
	is($w0->{'joined'}, 2, 'two other members joined (the leader excluded)');
	is($w0->{'pending'}, 1, 'one more is pending');
	ok(!$w0->{'ready'}, 'not ready at three');
	is($w0->{'want'}, 3, 'the wanted count is carried');
	my ($w1, $we1) = subs::agent_team_wait_members($common, 'web', 'lead-web', 2, 0);
	ok(!$we1 && $w1->{'ready'}, 'ready once the wanted count is met');
	is($w1->{'joined'}, 2, 'joined is the present other-member count');
	is_deeply([ map { $_->{'agent'} } @{ $w1->{'members'} } ], ['helper-1', 'helper-2'], 'the joined members are named');

	subs::agent_team_set_member_status($common, 'web', 'helper-2', 'done');
	my ($w2, $we2) = subs::agent_team_wait_members($common, 'web', 'lead-web', 2, 0);
	ok(!$we2 && !$w2->{'ready'}, 'a done member no longer counts');
	is($w2->{'joined'}, 1, 'one live helper remains');
	my ($wm, $wmerr) = subs::agent_team_wait_members($common, 'missing-team', 'lead-web', 1, 0);
	ok(!$wm && $wmerr =~ /no team missing-team/, 'wait_members refuses a missing team');

	# Leaderless team, taking the lead and a stale leader seat dropping.
	my ($lr, $lerr) = subs::agent_team_create($common, id => 'dbteam', task => 'db');
	ok(ref $lr eq 'HASH' && !$lerr, 'a team is created without a leader') or diag($lerr // '');
	is($lr->{'leader'}, '', 'the new team has no leader');
	is_deeply($lr->{'members'}, {}, 'the new team has no members yet');
	my ($ltaken, $lterr) = subs::agent_team_set_leader($common, 'dbteam', 'db-lead');
	ok(ref $ltaken eq 'HASH' && !$lterr, 'an agent takes the lead without being a member') or diag($lterr // '');
	is($ltaken->{'leader'}, 'db-lead', 'the taker is the leader');
	is($ltaken->{'members'}{'db-lead'}{'role'}, 'leader', 'the taker is added as the leader member');
	my $old_ts = time() - 7200;
	subs::agent_team_add_member($common, 'dbteam', 'db-worker');
	my ($r2) = subs::agent_team_load($common, 'dbteam');
	$r2->{'members'}{'db-lead'}{'last_seen'} = $old_ts;
	$r2->{'members'}{'db-worker'}{'last_seen'} = time();
	subs::agent_team_save($common, $r2);
	my ($ret, $rerr2) = subs::agent_team_retire_stale($common, id => 'dbteam', now => time());
	ok(ref $ret eq 'ARRAY' && !$rerr2, 'stale sweep on the taken team answers');
	my ($sr2) = subs::agent_team_load($common, 'dbteam');
	is($sr2->{'leader'}, '', 'the stale leader seat drops');
	ok($sr2->{'members'}{'db-worker'}, 'a live worker stays');
	is($sr2->{'members'}{'db-worker'}{'role'}, 'worker', 'the live worker is not auto-promoted');
}

# ---- team names: 200 task-themed pool, suggestions and create-time reuse -----
{
	my @pool = subs::agent_team_name_pool();
	is(scalar @pool, 200, 'the team name pool offers 200 names');
	is(scalar(keys %{ { map { lc($_) => 1 } @pool } }), 200, 'the 200 team names are unique');
	my @bad = grep { !subs::agent_team_valid_id($_) } @pool;
	is_deeply(\@bad, [], 'every team name is a valid team id');

	my $ncommon = tempdir(CLEANUP => 1);
	make_path("$ncommon/agent-claims");
	my $data = subs::agent_team_name_suggestions($ncommon,
		task => 'jawnql', title => 'sealed database engine replacing sqlite3', labels => ['database']);
	is(scalar @{ $data->{names} || [] }, 200, 'suggestions carry all 200 names');
	ok((grep { $_ eq 'data' } @{ $data->{themes} || [] }), 'the database task matches the data theme');
	my $data_pick = $data->{recommended}[0] // '';
	ok((grep { $_ eq $data_pick } @pool), 'the first recommendation comes from the pool');
	my $data2 = subs::agent_team_name_suggestions($ncommon,
		task => 'jawnql', title => 'sealed database engine replacing sqlite3', labels => ['database']);
	isnt(join(',', @{ $data->{names} || [] }), join(',', @{ $data2->{names} || [] }),
		'suggestions are reshuffled on each call');
	my %dargs = (task => 'jawnql', title => 'sealed database engine replacing sqlite3', labels => ['database'], seed => 'db-task-seed');
	my $picked = subs::agent_team_pick_name($ncommon, %dargs);
	my $seeded = subs::agent_team_name_suggestions($ncommon, %dargs);
	is($picked, $seeded->{recommended}[0] // '', 'the picked name is the first free recommendation');

	my ($named, $nerr) = subs::agent_team_create($ncommon, leader => 'lead-db', %dargs);
	ok($named && !$nerr, 'a team without an id is created from the recommendation') or diag($nerr // '');
	is($named->{id}, $picked, 'the new team takes the picked task-relevant name');
	my $alts = $named->{'alternatives'};
	is(ref $alts eq 'ARRAY' ? scalar(@$alts) : -1, 3, 'create returns only a few alternative names');
	is(scalar(keys %{ { map { lc($_) => 1 } @{ $alts || [] } } }), 3, 'the alternative names are distinct');
	ok(!(grep { lc($_) eq lc($named->{id}) } @{ $alts || [] }), 'the alternatives differ from the chosen name');
	ok((grep { $_ eq ($alts->[0] // '') } @pool), 'the alternatives come from the 200-name pool');
	my ($dupfit, $dferr) = subs::agent_team_create($ncommon, leader => 'lead-other', %dargs);
	ok($dupfit && !$dferr, 'a second create for the same task answers') or diag($dferr // '');
	is($dupfit->{id}, $named->{id}, 'create reuses the existing team that fits the task by default');
	ok($dupfit->{reused}, 'the reused team is marked reused');
	my ($other, $oerr) = subs::agent_team_create($ncommon, leader => 'lead-audio', task => 'studio audio patchbay');
	ok($other && !$oerr, 'a different task creates its own team') or diag($oerr // '');
	isnt($other->{id}, $named->{id}, 'a different task does not reuse the database team');
	unlike($other->{id}, qr/^\d+$/, 'the second auto-named team also takes a name');
}

done_testing();

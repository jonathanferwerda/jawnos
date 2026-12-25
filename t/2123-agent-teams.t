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

# ---- leadership transfer when the leader leaves -----------------------------
my ($rW2, $nW2) = subs::agent_team_remove_member($common, $id, 'worker-2');
is($rW2->{leader}, 'lead-1', 'removing a worker does not change leader');
my ($rL, $notice) = subs::agent_team_remove_member($common, $id, 'lead-1');
ok($rL, 'leader removed');
is($rL->{leader}, 'worker-1', 'leadership transfers to the remaining member');
is($rL->{members}{'worker-1'}{role}, 'leader', 'transferred member is leader role');
like($notice, qr/transferred to worker-1/, 'transfer notice');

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

# ---- compatibility with the existing ClaimMessages rules --------------------
my $hm = { priority => 'high', from => 'lead-1', to => "team:$id/worker-1",
	to_agents => ['worker-1'], team_id => $id, type => 'assign', correlation_id => $corr };
ok(subs::claim_message_is_piggyback($hm), 'a high team assign piggybacks');
ok(subs::claim_message_matches_agent($hm, 'worker-1'), 'ClaimMessages matches the target worker');
ok(!subs::claim_message_matches_agent($hm, 'worker-2'), 'ClaimMessages does not match a non-recipient');

done_testing();

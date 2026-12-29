#!/usr/bin/perl
# suite: fresh-perl
# tests-for: scripts/agent_teams.pl lib/JawnOS/Domain/AgentTeams.pm
# covers:    Slice 3a agent-teams CLI (board job 00000034, epic 00000031,
#            docs/agent-teams.md): dynamic-join leader promotion piggyback
#            (`add --notify --leader`) and the wait/heartbeat/reap operator
#            wrappers, end-to-end through the real scripts/agent_teams.pl against
#            an isolated temp board (AGENT_TEAMS_COMMON). Marked fresh-perl: it
#            spawns clean perl subprocesses; run_tests_fork COW children hit the
#            Name.pm preload recursion (job 00000093), so the runner execs a
#            fresh interpreter for this file.

use strict;
use warnings;

use Cwd qw(abs_path);
use File::Path qw(make_path);
use File::Temp qw(tempdir);
use FindBin;
use JSON::PP ();
use Test::More;
use IPC::Open3 qw(open3);
use Symbol qw(gensym);

my $root = abs_path("$FindBin::Bin/..");
chdir $root or die "cannot chdir to $root: $!";
my $script = "$root/scripts/agent_teams.pl";
ok(-f $script, 'agent_teams.pl exists');

my $JSON = JSON::PP->new->utf8->canonical;
my $common = tempdir(CLEANUP => 1);
make_path("$common/agent-claims");

sub run_cli {
	my (@args) = @_;
	local $ENV{'AGENT_TEAMS_COMMON'} = $common;
	my $err = gensym;
	my ($in, $out);
	my $pid = eval { open3($in, $out, $err, $^X, '-Ilib', $script, @args) };
	if (!$pid) {
		return (-1, undef, 'open3 failed: ' . $@, '');
	}
	close $in;
	local $/;
	my $stdout = <$out> // '';
	my $stderr = <$err> // '';
	waitpid($pid, 0);
	my $rc = $? >> 8;
	my $data = eval { $JSON->decode($stdout) };
	return ($rc, $data, $stderr, $stdout);
}

# --- team 1: create, dynamic add with leader promotion + notify piggyback ---
my ($rc, $d, $err) = run_cli('create', '--leader', 'lead-1', '--root-job', '00000034', '--json');
is($rc, 0, 'create rc=0') or diag('stderr=' . $err);
ok($d && $d->{ok}, 'create ok') or diag($err);
my $tid = $d && $d->{team}{id};
ok($tid, 'team id returned') or diag(explain($d));
unlike($tid, qr/^\d+$/, 'a CLI team without --id is named from the pool, not numbered');
ok(ref $d->{alternatives} eq 'ARRAY', 'CLI create returns an alternatives array');
is(scalar(@{ $d->{alternatives} || [] }), 3, 'CLI create gives only three alternative names');
is(scalar(keys %{ { map { lc($_) => 1 } @{ $d->{alternatives} || [] } } }), 3, 'the CLI alternatives are distinct');
ok(!(grep { lc($_) eq lc($tid) } @{ $d->{alternatives} || [] }), 'the CLI alternatives exclude the chosen id');

($rc, $d, $err) = run_cli('add', '--id', $tid, '--agent', 'worker-1', '--role', 'worker',
	'--leader', 'lead-1', '--notify', '--from', 'owner-1', '--json');
is($rc, 0, 'add --notify rc=0') or diag('stderr=' . $err);
ok($d && $d->{ok}, 'add ok');
is($d->{team}{leader}, 'lead-1', 'leader is lead-1');
is($d->{team}{members}{'lead-1'}{role}, 'leader', 'lead-1 rostered leader');
is($d->{team}{members}{'worker-1'}{role}, 'worker', 'worker-1 rostered worker');
my $note = $d->{notified};
ok($note, 'notify returned a message');
is($note->{type}, 'join', 'note type join');
is($note->{priority}, 'high', 'note high priority (piggyback)');
is($note->{to}, 'leader', 'note addressed to leader');
is_deeply($note->{to_agents}, ['lead-1'], 'note resolves to lead-1 only');
like($note->{text}, qr/worker-1 joined/, 'text says worker joined');
like($note->{text}, qr/You are the leader .lead-1./, 'text promotes lead-1');
ok(index($note->{text}, "team:$tid/worker-1") >= 0, 'text gives the assign address');

($rc, $d) = run_cli('roster', '--id', $tid, '--json');
is($rc, 0, 'roster rc=0');
is(scalar keys %{ $d->{team}{members} }, 2, 'two members on roster');

($rc, $d) = run_cli('receive', '--id', $tid, '--agent', 'lead-1', '--json');
is($rc, 0, 'receive leader rc=0');
is(scalar @{ $d->{messages} }, 1, 'leader mailbox has the join note');
is($d->{messages}[0]{id}, $note->{id}, 'mailbox note is the notify message');

($rc, $d) = run_cli('wait', '--id', $tid, '--agent', 'lead-1', '--wait', '2', '--json');
is($rc, 0, 'wait rc=0');
is(scalar @{ $d->{messages} }, 1, 'wait returns existing mail immediately');

($rc, $d) = run_cli('receive', '--id', $tid, '--agent', 'worker-1', '--json');
is($rc, 0, 'receive worker rc=0');
is(scalar @{ $d->{messages} }, 0, 'worker-1 does not get the leader-only note');

($rc, $d, $err) = run_cli('heartbeat', '--id', $tid, '--agent', 'worker-1', '--status', 'ready', '--json');
is($rc, 0, 'heartbeat rc=0') or diag('stderr=' . $err);
is($d->{team}{members}{'worker-1'}{status}, 'ready', 'heartbeat records status');

($rc, $d, $err) = run_cli('status', '--id', $tid, '--agent', 'worker-1', '--status', 'standby', '--json');
is($rc, 0, 'status standby rc=0') or diag('stderr=' . $err);
is($d->{team}{members}{'worker-1'}{status}, 'standby', 'status records standby');
($rc, $d, $err) = run_cli('status', '--id', $tid, '--agent', 'worker-1', '--status', 'joined', '--json');
is($rc, 0, 'status joined rc=0') or diag('stderr=' . $err);

($rc, $d, $err) = run_cli('reap', '--json');
is($rc, 0, 'reap rc=0') or diag('stderr=' . $err);
is(ref $d->{reaped}, 'ARRAY', 'reap returns an array');
is(scalar @{ $d->{reaped} }, 0, 'no expired assignments on a fresh team');

($rc, $d) = run_cli('wait', '--id', $tid, '--agent', 'nobody', '--timeout', '1', '--json');
is($rc, 0, 'empty wait rc=0');
is(scalar @{ $d->{messages} }, 0, 'wait for an unmatched agent times out with no mail');

# --- team 2: promotion from a leaderless team (the "you now lead" flow) ---
($rc, $d, $err) = run_cli('create', '--leader', 'tmp-lead', '--json');
is($rc, 0, 'create team2 rc=0') or diag('stderr=' . $err);
my $tid2 = $d->{team}{id};
ok($tid2, 'team2 id');
unlike($tid2, qr/^\d+$/, 'a second CLI team without --id also gets a name');
isnt($tid2, $tid, 'the second unnamed team picks a different free name');
run_cli('remove', '--id', $tid2, '--agent', 'tmp-lead', '--json');

($rc, $d, $err) = run_cli('add', '--id', $tid2, '--agent', 'worker-2',
	'--leader', 'new-lead', '--notify', '--from', 'owner-2', '--json');
is($rc, 0, 'promote add rc=0') or diag('stderr=' . $err);
ok($d && $d->{ok}, 'promote add ok');
is($d->{team}{leader}, 'new-lead', 'leader promoted from empty');
is($d->{team}{members}{'new-lead'}{role}, 'leader', 'new-lead added as leader');
ok($d->{notified}, 'promotion note sent');
is($d->{notified}{to_agents}[0], 'new-lead', 'promotion note addressed to new-lead');
like($d->{notified}{text}, qr/You are the leader .new-lead./, 'promotion text names new-lead');

# --- named team: create --id / --if-missing, self join, wait --joins -----------
($rc, $d, $err) = run_cli('create', '--id', 'web', '--leader', 'lead-web', '--task', 'web-join', '--json');
is($rc, 0, 'named create rc=0') or diag('stderr=' . $err);
ok($d && $d->{ok}, 'named create ok');
is($d->{team}{id}, 'web', 'create uses the explicit team id');
is($d->{created}, 1, 'a new team reports created=1');
is($d->{existing}, 0, 'a new team is not existing');

($rc, $d, $err) = run_cli('create', '--id', 'web', '--leader', 'other-lead', '--json');
is($rc, 1, 'duplicate named create is refused without --if-missing');
like($d->{error} // '', qr/already exists/, 'the refusal names the existing team');

($rc, $d, $err) = run_cli('create', '--id', 'web', '--leader', 'other-lead', '--if-missing', '--json');
is($rc, 0, 'create --if-missing rc=0') or diag('stderr=' . $err);
is($d->{existing}, 1, 'create --if-missing reports the existing team');
is($d->{created}, 0, 'create --if-missing reports created=0');
is($d->{team}{leader}, 'lead-web', 'create --if-missing keeps the existing leader');

($rc, $d, $err) = run_cli('join', '--id', 'web', '--agent', 'helper-1', '--host', 'box-a', '--json');
is($rc, 0, 'join rc=0') or diag('stderr=' . $err);
ok($d && $d->{ok}, 'join ok');
is($d->{member}, 'helper-1', 'join names the member');
is($d->{added}, 1, 'join reports added=1');
is($d->{team}{members}{'helper-1'}{host}, 'box-a', 'join records the helper host');
ok($d->{notified}, 'join notifies the leader by default');
is($d->{notified}{type}, 'join', 'join note type join');
is($d->{notified}{priority}, 'high', 'join note is high priority');
is_deeply($d->{notified}{to_agents}, ['lead-web'], 'join note addresses the leader');
like($d->{notified}{text}, qr/helper-1 joined/, 'join note names the helper');

($rc, $d, $err) = run_cli('join', '--id', 'web', '--agent', 'helper-1', '--json');
is($rc, 0, 'second join rc=0');
is($d->{already}, 1, 'second join reports already=1');
is($d->{added}, 0, 'second join reports added=0');
ok(!$d->{notified}, 'second join sends no second note');

($rc, $d, $err) = run_cli('join', '--id', 'web', '--agent', 'helper-2', '--no-notify', '--json');
is($rc, 0, 'quiet join rc=0');
ok(!$d->{notified}, '--no-notify suppresses the join note');

($rc, $d, $err) = run_cli('join', '--id', 'web', '--agent', 'helper-3', '--json');
is($rc, 0, 'third join rc=0');

($rc, $d, $err) = run_cli('list', '--json');
ok((grep { ($_->{id} // '') eq 'web' } @{ $d->{teams} || [] }), 'the named team appears in the team list');

($rc, $d, $err) = run_cli('wait', '--id', 'web', '--agent', 'lead-web', '--joins', '3', '--wait', '2', '--json');
is($rc, 0, 'wait --joins rc=0') or diag('stderr=' . $err);
ok($d && $d->{ready}, 'wait --joins is ready with three helpers');
is($d->{joined}, 3, 'three other members joined');
is($d->{pending}, 0, 'no pending helpers');
is_deeply([ map { $_->{agent} } @{ $d->{members} } ], ['helper-1', 'helper-2', 'helper-3'], 'the joined helpers are listed');

# wait --joins times out with ready=false and the count so far (exit 0).
($rc, $d, $err) = run_cli('create', '--id', 'web-wait', '--leader', 'lead-w', '--json');
is($rc, 0, 'create wait team rc=0');
($rc, $d, $err) = run_cli('join', '--id', 'web-wait', '--agent', 'only-one', '--json');
is($rc, 0, 'join wait team rc=0');
($rc, $d, $err) = run_cli('wait', '--id', 'web-wait', '--agent', 'lead-w', '--joins', '2', '--wait', '1', '--json');
is($rc, 0, 'timed-out wait --joins rc=0');
ok($d && !$d->{ready}, 'timed-out wait --joins is not ready');
is($d->{joined}, 1, 'the joined helper is counted');
is($d->{pending}, 1, 'the missing helper is pending');

# leaderless create and taking the lead through the CLI
($rc, $d, $err) = run_cli('create', '--id', 'db', '--json');
is($rc, 0, 'leaderless create rc=0') or diag('stderr=' . $err);
is($d->{team}{leader}, '', 'create without a leader makes a leaderless team');
is_deeply($d->{team}{members}, {}, 'the leaderless team has no members');
($rc, $d, $err) = run_cli('leader', '--id', 'db', '--agent', 'db-taker', '--json');
is($rc, 0, 'leader take rc=0') or diag('stderr=' . $err);
is($d->{team}{leader}, 'db-taker', 'leader sets the named agent');
is($d->{team}{members}{'db-taker'}{role}, 'leader', 'the taker joins the roster as leader');
{
	local $ENV{'JAWNOS_AGENT'} = 'coding-agent/db-lead';
	($rc, $d, $err) = run_cli('leader', '--id', 'db', '--json');
	is($rc, 0, 'leader without --agent rc=0') or diag('stderr=' . $err);
	is($d->{team}{leader}, 'coding-agent/db-lead', 'leader without --agent takes the lead as the acting agent');
}

done_testing();

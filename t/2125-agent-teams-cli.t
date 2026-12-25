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

done_testing();

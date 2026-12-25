#!/usr/bin/perl
# suite: fresh-perl
# tests-for: scripts/agent_teams.pl lib/JawnOS/Domain/AgentTeams.pm lib/JawnOS/Domain/ClaimMessages.pm docs/agent-teams.md
# covers:    Slice 4 end-to-end multi-thread team flow (job 00000035, epic
#            00000031, docs/agent-teams.md): an active leader, a dynamically
#            added worker with the piggyback leadership note, a correlated
#            assign -> ack -> result exchange collected by the leader, a lost
#            worker reaped and its slice requeued with a leader notification,
#            and a graceful shutdown. Drives the real scripts/agent_teams.pl
#            against an isolated temp board (AGENT_TEAMS_COMMON); the lease
#            expiry is the same direct roster edit t/2124 uses. Marked
#            fresh-perl: it spawns clean perl subprocesses (Name.pm preload
#            recursion, job 00000093), so the runner execs a fresh $^X.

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
chdir $root or die 'cannot chdir to ' . $root . ': ' . $!;
require "$root/lib/JawnOS/Domain/AgentTeams.pm";
require "$root/lib/JawnOS/Domain/ClaimMessages.pm";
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

sub tload {
	my ($id) = @_;
	my ($r, $e) = subs::agent_team_load($common, $id);
	die 'load ' . $id . ' failed: ' . ($e // '') if $e || !$r;
	return $r;
}

sub expire_lease {
	my ($id, $corr, $ago) = @_;
	$ago //= 10;
	my $r = tload($id);
	die 'no assignment ' . $corr unless $r->{assignments}{$corr};
	$r->{assignments}{$corr}{lease_until} = time() - $ago;
	subs::agent_team_save($common, $r);
}

# --- 1. leader creates the team and dynamically adds a worker ---------------
my ($rc, $d, $err) = run_cli('create', '--leader', 'lead-1', '--root-job', '00000035', '--task', 'agent-teams-e2e', '--json');
is($rc, 0, 'create rc=0') or diag('stderr=' . $err);
ok($d && $d->{ok}, 'create ok');
my $tid = $d && $d->{team}{id};
ok($tid, 'team id returned');

($rc, $d, $err) = run_cli('add', '--id', $tid, '--agent', 'worker-1', '--role', 'worker', '--leader', 'lead-1', '--notify', '--from', 'owner-1', '--json');
is($rc, 0, 'add --notify rc=0') or diag('stderr=' . $err);
ok($d && $d->{ok}, 'add ok');
is($d->{team}{leader}, 'lead-1', 'leader is lead-1');
is($d->{team}{members}{'lead-1'}{role}, 'leader', 'lead-1 rostered leader');
is($d->{team}{members}{'worker-1'}{role}, 'worker', 'worker-1 rostered worker');
my $note = $d->{notified};
ok($note, 'dynamic join sent a leadership note');
is($note->{type}, 'join', 'note type join');
is($note->{priority}, 'high', 'note is high-priority piggyback');
is($note->{to}, 'leader', 'note addressed to leader');
is_deeply($note->{to_agents}, ['lead-1'], 'note resolves to lead-1 only');
like($note->{text}, qr/worker-1 joined/, 'note says the worker joined');
like($note->{text}, qr/You are the leader .lead-1./, 'note promotes lead-1');
ok(index($note->{text}, 'team:' . $tid . '/worker-1') >= 0, 'note gives the assign address');
ok(subs::claim_message_is_piggyback($note), 'note is a ClaimMessages piggyback');
ok(subs::claim_message_matches_agent($note, 'lead-1'), 'piggyback matches the leader');
ok(!subs::claim_message_matches_agent($note, 'worker-1'), 'piggyback does not match the worker');

($rc, $d) = run_cli('receive', '--id', $tid, '--agent', 'lead-1', '--json');
is($rc, 0, 'leader receive join rc=0');
is(scalar @{ $d->{messages} }, 1, 'leader mailbox has the join note');
is($d->{messages}[0]{id}, $note->{id}, 'mailbox note is the notify message');

($rc, $d) = run_cli('receive', '--id', $tid, '--agent', 'worker-1', '--json');
is($rc, 0, 'worker receive before assign rc=0');
is(scalar @{ $d->{messages} }, 0, 'worker-1 has no leader-only mail');

# --- 2. correlated assign -> ack -> result, collected by the leader ----------
($rc, $d, $err) = run_cli('send', '--id', $tid, '--from', 'lead-1', '--to', 'team:' . $tid . '/worker-1',
	'--type', 'assign', '--priority', 'high', '--correlation-id', 'corr-e2e-1',
	'--text', 'wire the team e2e', '--json');
is($rc, 0, 'assign rc=0') or diag('stderr=' . $err);
ok($d && $d->{ok}, 'assign ok');
my $assign = $d->{message};
is($assign->{type}, 'assign', 'assign type');
is($assign->{correlation_id}, 'corr-e2e-1', 'assign carries the correlation');
is_deeply($assign->{to_agents}, ['worker-1'], 'assign addressed to worker-1');
my $rA = tload($tid);
is($rA->{assignments}{'corr-e2e-1'}{state}, 'queued', 'assignment queued');
is($rA->{members}{'worker-1'}{status}, 'busy', 'worker-1 marked busy');
ok($rA->{assignments}{'corr-e2e-1'}{lease_until}, 'assignment carries a lease');

($rc, $d) = run_cli('receive', '--id', $tid, '--agent', 'worker-1', '--json');
is($rc, 0, 'worker receive assign rc=0');
is(scalar @{ $d->{messages} }, 1, 'worker-1 has the assign');
is($d->{messages}[0]{id}, $assign->{id}, 'worker mail is the assign');
is($d->{messages}[0]{correlation_id}, 'corr-e2e-1', 'worker sees the correlation');

($rc, $d, $err) = run_cli('ack', '--id', $tid, '--from', 'worker-1', '--correlation-id', 'corr-e2e-1', '--json');
is($rc, 0, 'ack rc=0') or diag('stderr=' . $err);
ok($d && $d->{ok}, 'ack ok');
my $ack = $d->{message};
is($ack->{type}, 'ack', 'ack type');
is($ack->{correlation_id}, 'corr-e2e-1', 'ack carries the correlation');
is_deeply($ack->{to_agents}, ['lead-1'], 'ack routed to the leader');
is(tload($tid)->{assignments}{'corr-e2e-1'}{state}, 'acked', 'assignment queued -> acked');

($rc, $d, $err) = run_cli('result', '--id', $tid, '--from', 'worker-1', '--correlation-id', 'corr-e2e-1',
	'--text', 'roster and mailboxes wired', '--json');
is($rc, 0, 'result rc=0') or diag('stderr=' . $err);
ok($d && $d->{ok}, 'result ok');
my $result = $d->{message};
is($result->{type}, 'result', 'result type');
is($result->{correlation_id}, 'corr-e2e-1', 'result carries the correlation');
is_deeply($result->{to_agents}, ['lead-1'], 'result routed to the leader');
like($result->{text}, qr/roster and mailboxes wired/, 'result text');
my $rC = tload($tid);
is($rC->{assignments}{'corr-e2e-1'}{state}, 'replied', 'assignment acked -> replied');
is($rC->{assignments}{'corr-e2e-1'}{result_message_id}, $result->{id}, 'result linked on the assignment');
is($rC->{members}{'worker-1'}{status}, 'done', 'worker-1 done after the result');

($rc, $d) = run_cli('receive', '--id', $tid, '--agent', 'lead-1', '--json');
is($rc, 0, 'leader collect rc=0');
my @coll = grep { ($_->{type} // '') eq 'ack' || ($_->{type} // '') eq 'result' } @{ $d->{messages} };
is(scalar @coll, 2, 'leader collected one ack and one result');
is(scalar( grep { ($_->{type} // '') eq 'ack' && ($_->{correlation_id} // '') eq 'corr-e2e-1' } @coll ), 1, 'collected the ack for corr-e2e-1');
is(scalar( grep { ($_->{type} // '') eq 'result' && ($_->{correlation_id} // '') eq 'corr-e2e-1' } @coll ), 1, 'collected the result for corr-e2e-1');

# --- 3. a second worker, lost mid-slice, is reaped and requeued --------------
($rc, $d, $err) = run_cli('add', '--id', $tid, '--agent', 'worker-2', '--role', 'worker', '--json');
is($rc, 0, 'add worker-2 rc=0') or diag('stderr=' . $err);
ok($d && $d->{ok}, 'add worker-2 ok');
($rc, $d) = run_cli('receive', '--id', $tid, '--agent', 'worker-2', '--json');
is(scalar @{ $d->{messages} }, 0, 'worker-2 has no mail yet (no leader-only leak)');

($rc, $d, $err) = run_cli('send', '--id', $tid, '--from', 'lead-1', '--to', 'team:' . $tid . '/worker-2',
	'--type', 'assign', '--priority', 'high', '--correlation-id', 'corr-e2e-2',
	'--text', 'slice that will be lost', '--json');
is($rc, 0, 'assign worker-2 rc=0') or diag('stderr=' . $err);
ok($d && $d->{ok}, 'assign worker-2 ok');
my $rD = tload($tid);
is($rD->{assignments}{'corr-e2e-2'}{state}, 'queued', 'worker-2 assignment queued');
is($rD->{members}{'worker-2'}{status}, 'busy', 'worker-2 busy');

($rc, $d) = run_cli('receive', '--id', $tid, '--agent', 'worker-2', '--json');
is(scalar @{ $d->{messages} }, 1, 'worker-2 has its assign');
is($d->{messages}[0]{correlation_id}, 'corr-e2e-2', 'worker-2 mail correlation');
($rc, $d) = run_cli('receive', '--id', $tid, '--agent', 'worker-1', '--json');
is(scalar( grep { ($_->{correlation_id} // '') eq 'corr-e2e-2' } @{ $d->{messages} } ), 0,
	'worker-1 does not receive worker-2 slice');

expire_lease($tid, 'corr-e2e-2');
cmp_ok(tload($tid)->{assignments}{'corr-e2e-2'}{lease_until}, '<', time(), 'worker-2 lease is expired');

($rc, $d, $err) = run_cli('reap', '--from', 'reaper', '--json');
is($rc, 0, 'reap rc=0') or diag('stderr=' . $err);
ok($d && ref $d->{reaped} eq 'ARRAY', 'reap returns an array');
is(scalar @{ $d->{reaped} }, 1, 'one expired assignment reaped');
my $reaped_corr = $d->{reaped}[0]{corr} // $d->{reaped}[0]{correlation_id};
is($reaped_corr, 'corr-e2e-2', 'reaped the lost worker-2 assignment');
my $rF = tload($tid);
is($rF->{assignments}{'corr-e2e-2'}{state}, 'queued', 'lost slice requeued');
cmp_ok($rF->{assignments}{'corr-e2e-2'}{attempts}, '>=', 2, 'requeue bumped attempts');
ok(!$rF->{assignments}{'corr-e2e-2'}{lease_until}, 'requeued slice has no active lease');
is(($rF->{assignments}{'corr-e2e-2'}{last_worker} // $rF->{assignments}{'corr-e2e-2'}{worker}), 'worker-2', 'last worker recorded');
is($rF->{members}{'worker-2'}{status}, 'lost', 'worker-2 marked lost');

($rc, $d) = run_cli('receive', '--id', $tid, '--agent', 'lead-1', '--json');
my @lost = grep { ($_->{type} // '') eq 'error' && ($_->{correlation_id} // '') eq 'corr-e2e-2' } @{ $d->{messages} };
is(scalar @lost, 1, 'leader got one lost-worker notification');
is_deeply($lost[0]{to_agents}, ['lead-1'], 'lost-worker note addressed to the leader');
ok(subs::claim_message_is_piggyback($lost[0]), 'lost-worker note is a piggyback');
ok(subs::claim_message_matches_agent($lost[0], 'lead-1'), 'lost-worker note matches the leader');

($rc, $d) = run_cli('reap', '--from', 'reaper', '--json');
is(scalar @{ $d->{reaped} }, 0, 'second reap reaps nothing');
is(tload($tid)->{assignments}{'corr-e2e-2'}{attempts}, $rF->{assignments}{'corr-e2e-2'}{attempts}, 'no second attempts bump');
($rc, $d) = run_cli('receive', '--id', $tid, '--agent', 'lead-1', '--json');
is(scalar( grep { ($_->{type} // '') eq 'error' && ($_->{correlation_id} // '') eq 'corr-e2e-2' } @{ $d->{messages} } ), 1,
	'still only one lost-worker notification');

# --- 4. graceful shutdown ----------------------------------------------------
($rc, $d, $err) = run_cli('close', '--id', $tid, '--from', 'worker-1', '--text', 'standing down after result', '--json');
is($rc, 0, 'close rc=0') or diag('stderr=' . $err);
ok($d && $d->{ok}, 'close ok');
my $close = $d->{message};
is($close->{type}, 'shutdown', 'close sends a shutdown message');
is_deeply($close->{to_agents}, ['lead-1'], 'shutdown routed to the leader');
like($close->{text}, qr/standing down after result/, 'shutdown text kept');
($rc, $d) = run_cli('receive', '--id', $tid, '--agent', 'lead-1', '--json');
is(scalar( grep { ($_->{type} // '') eq 'shutdown' } @{ $d->{messages} } ), 1, 'leader received the graceful shutdown');

done_testing();

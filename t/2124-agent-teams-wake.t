#!/usr/bin/perl
# tests-for: lib/JawnOS/Domain/AgentTeams.pm scripts/agent_teams.pl
# covers:    Slice 2 wake/blocking receive + worker lifecycle (job 00000033,
#            epic 00000031, docs/agent-teams.md): bounded long-poll wait that
#            returns assigned mail (no busy spin), heartbeat lease extension,
#            and idempotent lost-worker reap -> requeue + leader notification
#            with no double notify / double requeue.
#
# Note: the blocked-then-arrives cross-process wake is not unit-tested with a
# real fork(): run_tests_fork supervises forked grandchildren, and the portable
# wake primitive is the lock-free dir scan + sleep loop exercised here. The
# websocket/thread-run idle wake and the MCP tee/fork mid-call fold are Slice 3
# runtime integration (board message 00000081).
#
# suite: fresh-perl
# This wait/lease/reap lifecycle test must run in a clean perl interpreter,
# not run_tests_fork's copy-on-write app-preloaded child (the inherited
# Loader/AUTOLOAD + flock state makes the supervised child skip the lease
# recovery path; prove/fresh perl is green). The fork runner honors this
# marker by exec'ing a fresh $^X subprocess under the same timeout/pool/capture.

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

sub new_team {
	my ($leader) = @_;
	$leader //= 'lead-1';
	my ($r, $e) = subs::agent_team_create($common,
		leader => $leader, root_job => '00000033', task => 'agent-teams-slice-2', agent => $leader);
	die "create failed: $e" if $e || !$r;
	my $id = $r->{id};
	subs::agent_team_add_member($common, $id, 'worker-1', role => 'worker');
	subs::agent_team_add_member($common, $id, 'worker-2', role => 'worker');
	return $id;
}

sub roster {
	my ($id) = @_;
	my ($r, $e) = subs::agent_team_load($common, $id);
	die "load failed: $e" if $e || !$r;
	return $r;
}

sub expire_lease {
	my ($id, $corr, $ago) = @_;
	$ago //= 10;
	my $r = roster($id);
	die "no assignment $corr" unless $r->{assignments}{$corr};
	$r->{assignments}{$corr}{lease_until} = time() - $ago;
	subs::agent_team_save($common, $r);
}

# ---- long-poll wait primitive (separate team; no fork) ----------------------
my $wake_id = new_team();

# Assigned mail already present: the idle worker's blocking wait returns it via
# the same lock-free scan an external writer/websocket wake would satisfy.
subs::agent_team_send($common, $wake_id, 'lead-1', "team:$wake_id/worker-1",
	'wake up: slice 2 mail', type => 'assign', priority => 'high');
{
	my $start = time();
	my ($msgs, $we) = subs::agent_team_wait_mail($common, $wake_id, 'worker-1', 5);
	my $elapsed = time() - $start;
	ok(!$we, 'wait_mail no error') or diag("we=$we");
	is(ref($msgs), 'ARRAY', 'wait_mail returns an arrayref');
	is(scalar(@$msgs), 1, 'wait returns the pending assign');
	is($msgs->[0]{type}, 'assign', 'message is the assign');
	is_deeply($msgs->[0]{to_agents}, ['worker-1'], 'addressed to worker-1');
	cmp_ok($elapsed, '<', 5, 'returns promptly when mail is present');
}

# Bounded empty wait for a worker with no mail: sleeps cooperatively, no spin.
{
	my $start = time();
	my ($empty, $te) = subs::agent_team_wait_mail($common, $wake_id, 'worker-2', 1);
	my $elapsed = time() - $start;
	ok(!$te, 'timeout wait no error');
	is(ref($empty), 'ARRAY', 'timeout returns an arrayref');
	is(scalar(@$empty), 0, 'worker-2 has no mail -> empty');
	cmp_ok($elapsed, '>=', 1, 'timeout waited the bounded duration');
	cmp_ok($elapsed, '<', 4, 'timeout did not over-wait');
}

# ---- heartbeat extends a live lease; lost worker is reaped + notified --------
# Fresh team so the lifecycle roster holds exactly the two assignments below.
my $id = new_team();

my ($a1, $ae1) = subs::agent_team_send($common, $id, 'lead-1', "team:$id/worker-1",
	'first slice', type => 'assign', priority => 'high');
ok(!$ae1, 'assign w1 sent') or diag("ae1=$ae1");
my $corr1 = $a1->{correlation_id};
my ($a2, $ae2) = subs::agent_team_send($common, $id, 'lead-1', "team:$id/worker-2",
	'second slice', type => 'assign', priority => 'high');
ok(!$ae2, 'assign w2 sent') or diag("ae2=$ae2");
my $corr2 = $a2->{correlation_id};
ok($corr1 && $corr2, 'two correlations');

# Both leases go stale...
expire_lease($id, $corr1);
expire_lease($id, $corr2);

# ...but worker-1 heartbeats (live, busy on corr1), extending its lease.
my ($hb, $hbe) = subs::agent_team_heartbeat($common, $id, 'worker-1',
	status => 'busy', correlation_id => $corr1);
ok(!$hbe, 'heartbeat ok') or diag("hbe=$hbe");
ok($hb->{members}{'worker-1'}{last_seen}, 'heartbeat records last_seen');
my $after_hb = roster($id);
cmp_ok($after_hb->{assignments}{$corr1}{lease_until}, '>', time(),
	'heartbeat extends the live lease into the future');

# Reap: only the truly lost worker-2 (stale lease, no heartbeat).
my ($reaped, $re) = subs::agent_team_reap_expired($common, id => $id, agent => 'reaper');
ok(!$re, 'reap ok') or diag("re=$re");
is(ref($reaped), 'ARRAY', 'reap returns arrayref');
my @reaped_corrs = sort map { $_->{corr} // $_->{correlation_id} // '' } @$reaped;
is_deeply(\@reaped_corrs, [$corr2], 'only the expired, non-heartbeating worker is reaped');

my $r = roster($id);
my $as2 = $r->{assignments}{$corr2};
is($as2->{state}, 'queued', 'lost assignment requeued');
cmp_ok($as2->{attempts}, '>=', 2, 'requeue bumped attempts');
ok(!$as2->{lease_until}, 'requeued assignment has no active lease (no double reap)');
is($r->{members}{'worker-2'}{status}, 'lost', 'worker-2 marked lost');
is($as2->{last_worker} // $as2->{worker}, 'worker-2', 'last worker recorded');

# worker-1 / corr1 untouched.
my $as1 = $r->{assignments}{$corr1};
is($as1->{attempts}, 1, 'live worker assignment not requeued');
isnt($as1->{state}, 'error', 'live assignment not errored');

# Leader got exactly one high/piggyback notification for corr2.
my ($lin, $le) = subs::agent_team_receive($common, $id, 'lead-1');
ok(!$le, 'leader receive ok');
my @notes2 = grep {
	($_->{type} // '') eq 'error' && (($_->{correlation_id} // '') eq $corr2)
} @$lin;
is(scalar(@notes2), 1, 'one leader notification for the lost slice');
my $note = $notes2[0];
is($note->{to}, 'leader', 'notification addressed to leader');
is_deeply($note->{to_agents}, ['lead-1'], 'notification resolves to the leader agent');
ok(subs::claim_message_is_piggyback($note), 'lost-worker note is high/piggyback');
ok(subs::claim_message_matches_agent($note, 'lead-1'), 'note matches leader');
ok(!subs::claim_message_matches_agent($note, 'worker-2'), 'note does not match the lost worker');

# Idempotent: a second reap notifies/requeues nothing new.
my ($reaped2, $re2) = subs::agent_team_reap_expired($common, id => $id, agent => 'reaper');
ok(!$re2, 'second reap ok');
is(scalar(@$reaped2), 0, 'second reap is a no-op');
my $r2b = roster($id);
is($r2b->{assignments}{$corr2}{attempts}, $as2->{attempts}, 'no second attempts bump');
my ($lin2) = subs::agent_team_receive($common, $id, 'lead-1');
my @notes2b = grep {
	($_->{type} // '') eq 'error' && (($_->{correlation_id} // '') eq $corr2)
} @$lin2;
is(scalar(@notes2b), 1, 'no duplicate leader notification');

# ---- claim/tool pulse renews the agent's active assignment leases -----------
{
	my $pe = new_team('lead-pulse');
	subs::agent_team_add_member($common, $pe, 'pulse-worker', role => 'worker');
	subs::agent_team_add_member($common, $pe, 'pulse-term', role => 'worker');
	my ($pa, $pae) = subs::agent_team_send($common, $pe, 'lead-pulse', "team:$pe/pulse-worker",
		'pulse slice', type => 'assign', priority => 'high');
	ok(!$pae, 'pulse assign sent') or diag("pae=$pae");
	my $pc = $pa->{correlation_id};
	my ($tx, $txe) = subs::agent_team_send($common, $pe, 'lead-pulse', "team:$pe/pulse-term",
		'terminal slice', type => 'assign', priority => 'high');
	ok(!$txe, 'terminal assign sent') or diag("txe=$txe");
	my $tc = $tx->{correlation_id};
	expire_lease($pe, $pc);
	expire_lease($pe, $tc);
	my $rr = roster($pe);
	$rr->{assignments}{$tc}{state} = 'replied';
	$rr->{members}{'pulse-worker'}{last_seen} = time() - 500;
	subs::agent_team_save($common, $rr);
	my $ext = subs::agent_team_extend_agent_leases($common, 'pulse-worker', now => time());
	ok($ext->{ok} && $ext->{extended} == 1, 'the pulse extends only this worker\'s active assignment lease')
		or diag($JSON->encode($ext));
	my $after = roster($pe);
	cmp_ok($after->{assignments}{$pc}{lease_until}, '>', time(), 'the active assignment lease is renewed into the future');
	ok($after->{members}{'pulse-worker'}{last_seen} >= time() - 2, 'the member last_seen is refreshed');
	is($after->{assignments}{$tc}{state}, 'replied', 'a terminal assignment is left unchanged');
	my $sc = 'mcp:zed/pulsescope';
	subs::agent_team_add_member($common, $pe, $sc, role => 'worker');
	my ($ma, $mae) = subs::agent_team_send($common, $pe, 'lead-pulse', "team:$pe/$sc",
		'scoped slice', type => 'assign', priority => 'high');
	ok(!$mae, 'scoped assign sent') or diag("mae=$mae");
	my $mc = $ma->{correlation_id};
	my $r2 = roster($pe);
	$r2->{assignments}{$mc}{worker} = 'mcp:zed';
	$r2->{assignments}{$mc}{lease_until} = time() - 5;
	subs::agent_team_save($common, $r2);
	my $ext2 = subs::agent_team_extend_agent_leases($common, $sc);
	ok($ext2->{ok} && $ext2->{extended} == 1, 'a scoped mcp pulse extends a bare-label assignment lease')
		or diag($JSON->encode($ext2));
	my $r3 = roster($pe);
	cmp_ok($r3->{assignments}{$mc}{lease_until}, '>', time(), 'the bare-label lease is renewed');
}

# ---- a loiter pauses the agent's active assignment lease --------------------
{
	my $le = new_team('lead-lease');
	subs::agent_team_add_member($common, $le, 'lease-worker', role => 'worker');
	my ($la, $lae) = subs::agent_team_send($common, $le, 'lead-lease', "team:$le/lease-worker",
		'lease slice', type => 'assign', priority => 'high');
	ok(!$lae, 'lease assign sent') or diag("lae=$lae");
	my $lc = $la->{correlation_id};
	my $lnow = time();
	my $rr = roster($le);
	$rr->{assignments}{$lc}{lease_until} = $lnow + 100;
	subs::agent_team_save($common, $rr);
	my $p = subs::agent_team_lease_pause($common, 'lease-worker', now => $lnow, seconds => 600);
	ok($p->{ok} && $p->{paused} == 1, 'the loiter pause marks the active assignment') or diag($JSON->encode($p));
	my $pr = roster($le);
	is($pr->{assignments}{$lc}{lease_paused_at}, $lnow, 'the pause records when it started');
	is($pr->{assignments}{$lc}{lease_pause_until}, $lnow + 600, 'and its ceiling');
	my $ext = subs::agent_team_extend_agent_leases($common, 'lease-worker', now => $lnow + 50);
	is($ext->{extended}, 0, 'the tool pulse leaves a paused assignment frozen');
	is(roster($le)->{assignments}{$lc}{lease_until}, $lnow + 100, 'the frozen lease_until is unchanged');
	$pr = roster($le);
	$pr->{assignments}{$lc}{lease_paused_at} = time() - 100;
	$pr->{assignments}{$lc}{lease_pause_until} = time() + 500;
	$pr->{assignments}{$lc}{lease_until} = time() - 10;
	subs::agent_team_save($common, $pr);
	my ($reaped, $re) = subs::agent_team_reap_expired($common, id => $le, agent => 'reaper');
	ok(!$re, 'reap while paused ok');
	is(scalar(@$reaped), 0, 'a paused assignment is not reaped even with its lease past');
	$pr = roster($le);
	$pr->{assignments}{$lc}{lease_paused_at} = time() - 500;
	$pr->{assignments}{$lc}{lease_pause_until} = time() + 500;
	$pr->{assignments}{$lc}{lease_until} = time() - 400;
	subs::agent_team_save($common, $pr);
	my $rs = subs::agent_team_lease_resume($common, 'lease-worker', now => time());
	ok($rs->{ok} && $rs->{resumed} == 1, 'resume clears the pause') or diag($JSON->encode($rs));
	my $after = roster($le);
	ok(!defined $after->{assignments}{$lc}{lease_paused_at}, 'pause fields are cleared on resume');
	cmp_ok($after->{assignments}{$lc}{lease_until}, '>=', time() + 95, 'the remaining lease time is restored');
	cmp_ok($after->{assignments}{$lc}{lease_until}, '<=', time() + 105, 'without adding the paused time');
}

done_testing();

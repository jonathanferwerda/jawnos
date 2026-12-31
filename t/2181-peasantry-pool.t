#!/usr/bin/perl
# suite: fresh-perl
# tests-for: lib/JawnOS/Domain/Peasantry.pm scripts/agent_teams.pl lib/JawnOS/Domain/Loader.pm
# covers:    Peasantry Slice 1 (board job 00000277, epic 00000276): the idle-worker
#            pool under agent-claims/peasants/ - register/list with the 30-minute
#            lease cap, conscript into a team with the leader join note, return to
#            the peasantry, heartbeat lease extension, busy/team conflicts and
#            reap of expired leases. End-to-end through scripts/agent_teams.pl
#            against an isolated temp board (AGENT_TEAMS_COMMON). Marked fresh-perl:
#            it spawns clean perl subprocesses, as t/2125 does.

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
my $pool_dir = "$common/agent-claims/peasants";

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

sub pool_file_for {
	my ($agent) = @_;
	for my $f (glob("$pool_dir/*.json")) {
		open(my $fh, '<', $f) or next;
		local $/;
		my $raw = <$fh>;
		close $fh;
		my $r = eval { $JSON->decode($raw // '') };
		return $f if ref $r eq 'HASH' && ($r->{'agent'} // '') eq $agent;
	}
	return undef;
}

sub peasant_in_list {
	my ($list, $agent) = @_;
	return scalar grep { ($_->{'agent'} // '') eq $agent } @{ (ref $list eq 'ARRAY' ? $list : []) };
}

# ---- register, lease cap, list ----------------------------------------------
my ($rc, $d, $err) = run_cli('peasant', 'register', '--agent', 'peasant-1',
	'--character', 'squirrelly', '--model', '@box/qwen', '--thread', 'th-1',
	'--host', 'box', '--ttl', '60', '--json');
is($rc, 0, 'peasant register rc=0') or diag('stderr=' . $err);
ok($d && $d->{ok}, 'register ok') or diag($err . explain($d));
my $p1 = $d->{peasant};
is($p1->{agent}, 'peasant-1', 'agent recorded');
is($p1->{status}, 'idle', 'registered peasant is idle');
is($p1->{character}, 'squirrelly', 'character recorded');
is($p1->{model}, '@box/qwen', 'model binding recorded');
is($p1->{thread}, 'th-1', 'thread recorded');
is($p1->{host}, 'box', 'host recorded');
is($p1->{lease_ttl}, 60, 'requested ttl honoured');
is($p1->{lease_until} - $p1->{parked_at}, 60, 'lease ends 60s after parking');

($rc, $d, $err) = run_cli('peasant', 'register', '--agent', 'peasant-cap', '--ttl', '99999', '--json');
is($rc, 0, 'register capped lease rc=0') or diag('stderr=' . $err);
is($d->{peasant}{lease_ttl}, 1800, 'lease ttl is capped at 1800s');
is($d->{peasant}{lease_until} - $d->{peasant}{parked_at}, 1800, 'capped lease ends 1800s after parking');

($rc, $d) = run_cli('peasant', 'list', '--json');
is($rc, 0, 'peasant list rc=0');
is(scalar @{ $d->{peasants} }, 2, 'both registered peasants listed');
is(peasant_in_list($d->{peasants}, 'peasant-1'), 1, 'peasant-1 in list');

($rc, $d) = run_cli('peasant', 'list', '--agent', 'peasant-1', '--json');
is(scalar @{ $d->{peasants} }, 1, 'agent filter narrows the list');

# ---- create team and conscript with the join note ---------------------------
($rc, $d, $err) = run_cli('create', '--leader', 'lead-1', '--root-job', '00000277', '--json');
is($rc, 0, 'create team rc=0') or diag('stderr=' . $err);
my $tid = $d->{team}{id};
ok($tid, 'team id returned');

($rc, $d, $err) = run_cli('peasant', 'take', '--agent', 'peasant-1', '--id', $tid,
	'--from', 'owner-1', '--json');
is($rc, 0, 'peasant take rc=0') or diag('stderr=' . $err);
ok($d && $d->{ok}, 'take ok') or diag($err . explain($d));
is($d->{peasant}{status}, 'busy', 'conscripted peasant is busy');
is($d->{peasant}{team_id}, $tid, 'conscripted peasant points at the team');
is($d->{team}{members}{'peasant-1'}{role}, 'worker', 'member rostered as worker');
is($d->{team}{members}{'peasant-1'}{status}, 'ready', 'member rostered ready');
is($d->{team}{members}{'peasant-1'}{thread}, 'th-1', 'member carries the peasant thread');
my $note = $d->{notified};
ok($note, 'join note returned by default');
is($note->{type}, 'join', 'join note type');
is($note->{priority}, 'high', 'join note high priority');
is($note->{to}, 'leader', 'join note addressed to leader');
is_deeply($note->{to_agents}, ['lead-1'], 'join note reaches lead-1 only');
like($note->{text}, qr/peasant-1 joined from the peasantry/, 'join note names the peasant');
like($note->{text}, qr/as squirrelly/, 'join note names the character');
like($note->{text}, qr/model \@box\/qwen/, 'join note names the model');
like($note->{text}, qr/You are the leader \(lead-1\)/, 'join note confirms the leader');

($rc, $d) = run_cli('receive', '--id', $tid, '--agent', 'lead-1', '--json');
is(scalar @{ $d->{messages} }, 1, 'leader mailbox has the join note');
is($d->{messages}[0]{id}, $note->{id}, 'mailbox note is the notify message');
($rc, $d) = run_cli('receive', '--id', $tid, '--agent', 'peasant-1', '--json');
is(scalar @{ $d->{messages} }, 0, 'worker does not receive the leader-only note');

($rc, $d) = run_cli('peasant', 'list', '--status', 'busy', '--json');
is(scalar @{ $d->{peasants} }, 1, 'busy filter shows the conscripted peasant');
is($d->{peasants}[0]{agent}, 'peasant-1', 'busy entry is peasant-1');

# ---- conflicts: a worker is in the pool or on one team, never both ----------
($rc, $d, $err) = run_cli('peasant', 'register', '--agent', 'peasant-1', '--json');
is($rc, 1, 'register refuses a busy peasant');
ok($d && !$d->{ok}, 'register refusal is not ok');
like($d->{error}, qr/already busy on team/, 'refusal names the team state');

($rc, $d, $err) = run_cli('peasant', 'take', '--agent', 'peasant-1', '--id', $tid, '--json');
is($rc, 1, 'take refuses a busy peasant');
like($d->{error}, qr/is busy/, 'take refusal names busy');

($rc, $d, $err) = run_cli('peasant', 'remove', '--agent', 'peasant-1', '--json');
is($rc, 1, 'remove refuses a busy peasant');
like($d->{error}, qr/return it first/, 'remove refusal says to return it first');

($rc, $d, $err) = run_cli('add', '--id', $tid, '--agent', 'ghost-1', '--json');
is($rc, 0, 'ghost-1 added straight to the team') or diag('stderr=' . $err);
($rc, $d, $err) = run_cli('peasant', 'register', '--agent', 'ghost-1', '--json');
is($rc, 1, 'register refuses an agent already on a team');
like($d->{error}, qr/already in team/, 'refusal names the team conflict');
run_cli('remove', '--id', $tid, '--agent', 'ghost-1', '--json');

# ---- return to the peasantry ------------------------------------------------
($rc, $d, $err) = run_cli('peasant', 'return', '--agent', 'peasant-1', '--json');
is($rc, 0, 'peasant return rc=0') or diag('stderr=' . $err);
ok($d && $d->{ok}, 'return ok') or diag($err . explain($d));
is($d->{peasant}{status}, 'idle', 'returned peasant is idle');
ok(!defined $d->{peasant}{team_id} || !length $d->{peasant}{team_id}, 'returned peasant has no team');
is($d->{peasant}{character}, 'squirrelly', 'return preserves the character');
is($d->{peasant}{model}, '@box/qwen', 'return preserves the model binding');
($rc, $d) = run_cli('roster', '--id', $tid, '--json');
ok(!exists $d->{team}{members}{'peasant-1'}, 'returned peasant is off the roster');

($rc, $d) = run_cli('peasant', 'list', '--status', 'idle', '--json');
is(peasant_in_list($d->{peasants}, 'peasant-1'), 1, 'returned peasant is idle in the pool');

# ---- --no-notify conscription ------------------------------------------------
($rc, $d, $err) = run_cli('peasant', 'take', '--agent', 'peasant-cap', '--id', $tid,
	'--from', 'owner-1', '--no-notify', '--json');
is($rc, 0, 'take --no-notify rc=0') or diag('stderr=' . $err);
ok(!$d->{notified}, 'no join note with --no-notify');
is($d->{team}{members}{'peasant-cap'}{status}, 'ready', 'silent conscript still rostered');
($rc, $d) = run_cli('receive', '--id', $tid, '--agent', 'lead-1', '--since-id', $note->{id}, '--json');
is(scalar @{ $d->{messages} }, 0, 'leader gets no second note');
run_cli('peasant', 'return', '--agent', 'peasant-cap', '--json');

# ---- leaderless team: member added, note reports no leader -------------------
($rc, $d, $err) = run_cli('create', '--leader', 'temp-lead', '--json');
is($rc, 0, 'create team2 rc=0') or diag('stderr=' . $err);
my $tid2 = $d->{team}{id};
($rc, $d) = run_cli('remove', '--id', $tid2, '--agent', 'temp-lead', '--json');
is($rc, 0, 'temp-lead removed, team2 leaderless');
($rc, $d, $err) = run_cli('peasant', 'take', '--agent', 'peasant-cap', '--id', $tid2,
	'--from', 'owner-1', '--json');
is($rc, 0, 'take into leaderless team rc=0') or diag('stderr=' . $err);
is($d->{team}{members}{'peasant-cap'}{role}, 'worker', 'member added to leaderless team');
like($d->{notice}, qr/no leader to notify/, 'take reports no leader to notify');
run_cli('peasant', 'return', '--agent', 'peasant-cap', '--json');

# ---- an idle record rostered on another team is still on that team ----------
{
	my $rpath = "$common/agent-claims/teams/$tid2.json";
	open(my $rfh, '<:raw', $rpath) or die "read $rpath: $!";
	my $raw = do { local $/; <$rfh> };
	close $rfh;
	my $roster = $JSON->decode($raw);
	$roster->{members}{'peasant-1'} = {
		agent => 'peasant-1', role => 'worker', status => 'joined', last_seen => time(),
	};
	open(my $wfh, '>:raw', $rpath) or die "write $rpath: $!";
	print $wfh $JSON->encode($roster);
	close $wfh;
	($rc, $d, $err) = run_cli('peasant', 'take', '--agent', 'peasant-1', '--id', $tid, '--json');
	is($rc, 1, 'take refuses an agent rostered on another team');
	like($d->{error}, qr/already on team \Q$tid2\E/, 'take refusal names the other team');
	run_cli('remove', '--id', $tid2, '--agent', 'peasant-1', '--json');
}

# ---- heartbeat refreshes the lease, never past the 30-minute ceiling ---------
($rc, $d, $err) = run_cli('peasant', 'register', '--agent', 'peasant-hb', '--ttl', '30', '--json');
is($rc, 0, 'heartbeat peasant registered') or diag('stderr=' . $err);
my $lease1 = $d->{peasant}{lease_until};
($rc, $d, $err) = run_cli('peasant', 'heartbeat', '--agent', 'peasant-hb', '--ttl', '300', '--json');
is($rc, 0, 'heartbeat rc=0') or diag('stderr=' . $err);
is($d->{peasant}{lease_ttl}, 300, 'heartbeat sets the new ttl');
ok($d->{peasant}{lease_until} >= $lease1, 'heartbeat does not shorten the lease');
($rc, $d, $err) = run_cli('peasant', 'heartbeat', '--agent', 'peasant-hb', '--ttl', '99999', '--json');
is($rc, 0, 'heartbeat cap rc=0') or diag('stderr=' . $err);
is($d->{peasant}{lease_ttl}, 1800, 'heartbeat ttl capped at 1800s');
ok($d->{peasant}{lease_until} <= $d->{peasant}{parked_at} + 1800, 'heartbeat never passes the park ceiling');

# ---- reap an expired lease ---------------------------------------------------
my $hb_file = pool_file_for('peasant-hb');
ok($hb_file, 'found peasant-hb pool file');
if ($hb_file) {
	open(my $in, '<', $hb_file) or die "open $hb_file: $!";
	local $/;
	my $raw = <$in>;
	close $in;
	my $rec = $JSON->decode($raw);
	$rec->{lease_until} = time() - 5;
	open(my $out, '>', $hb_file) or die "write $hb_file: $!";
	print $out $JSON->encode($rec);
	close $out;
}
($rc, $d, $err) = run_cli('peasant', 'reap', '--json');
is($rc, 0, 'peasant reap rc=0') or diag('stderr=' . $err);
my ($reaped) = grep { ($_->{agent} // '') eq 'peasant-hb' } @{ $d->{reaped} || [] };
ok($reaped, 'expired peasant is reaped');
is($reaped->{reason}, 'lease_expired', 'reap records the lease expiry reason');
is($reaped->{character}, 'squirrelly', 'reaped shape carries character when set') if ($reaped && $reaped->{character});
($rc, $d) = run_cli('peasant', 'list', '--json');
is(peasant_in_list($d->{peasants}, 'peasant-hb'), 0, 'reaped peasant is gone from the pool');
($rc, $d) = run_cli('peasant', 'reap', '--json');
is(scalar(grep { ($_->{agent} // '') eq 'peasant-hb' } @{ $d->{reaped} || [] }), 0, 'second reap is idempotent');

# ---- remove an idle peasant --------------------------------------------------
($rc, $d, $err) = run_cli('peasant', 'remove', '--agent', 'peasant-1', '--json');
is($rc, 0, 'remove idle peasant rc=0') or diag('stderr=' . $err);
is($d->{peasant}{agent}, 'peasant-1', 'remove returns the removed record');
($rc, $d) = run_cli('peasant', 'list', '--json');
is(peasant_in_list($d->{peasants}, 'peasant-1'), 0, 'removed peasant is gone from the pool');

done_testing();

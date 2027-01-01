#!/usr/bin/perl
# suite: fresh-perl
# tests-for: lib/JawnOS/Domain/AgentTeams.pm lib/JawnOS/Domain/AgentTeamsAssign.pm lib/JawnOS/Domain/Peasantry.pm lib/JawnOS/Domain/AgentNames.pm lib/JawnOS/Domain/Loader.pm scripts/agent_write_mcp.pl scripts/agent_teams.pl docs/agent-teams.md
# covers:    IDE (mcp) team agents expire after 7 minutes unseen unless a command
#            is in flight; retired agents leave the roster and worker pool while
#            keeping their name record and uuid; assignment and the leader
#            cycle skip stale IDE members; stale busy IDE pool records are reaped.

use strict;
use warnings;

use Cwd qw(abs_path);
use Digest::SHA qw(sha1_hex);
use File::Path qw(make_path);
use File::Temp qw(tempdir);
use FindBin;
use JSON::PP ();
use Test::More;

my $root = abs_path("$FindBin::Bin/..");
require "$root/lib/JawnOS/Domain/AgentTeams.pm";
require "$root/lib/JawnOS/Domain/AgentNames.pm";
require "$root/lib/JawnOS/Domain/Peasantry.pm";
require "$root/lib/JawnOS/Domain/AgentTeamsAssign.pm";

sub fresh_board {
	my $common = tempdir(CLEANUP => 1);
	make_path("$common/agent-claims/teams", "$common/agent-claims/peasants", "$common/agent-claims/jobs");
	return $common;
}

sub roster_of {
	my ($common, $id) = @_;
	my ($r) = subs::agent_team_load($common, $id);
	return $r;
}

is(subs::agent_team_stale_secs(), 3600, 'the house roster staleness window stays one hour');
is(subs::agent_team_ide_stale_secs(), 420, 'the IDE roster staleness window is seven minutes');

my $now = time();

# ---- retire: stale IDE members leave, running/fresh/house stay ---------------
{
	my $common = fresh_board();
	subs::agent_team_create($common, id => 'ideteam', leader => 'mcp:zed/lead');
	for my $a (qw(mcp:zed/old mcp:zed/running mcp:zed/fresh coding-agent/old)) {
		subs::agent_team_add_member($common, 'ideteam', $a, role => 'worker');
	}
	my $r = roster_of($common, 'ideteam');
	$r->{'members'}{'mcp:zed/old'}{'last_seen'} = $now - 500;
	$r->{'members'}{'mcp:zed/running'}{'last_seen'} = $now - 500;
	$r->{'members'}{'mcp:zed/fresh'}{'last_seen'} = $now - 60;
	$r->{'members'}{'coding-agent/old'}{'last_seen'} = $now - 500;
	subs::agent_team_save($common, $r);

	subs::agent_team_write_json_atomic("$common/agent-claims/peasants/" . sha1_hex('mcp:zed/old') . '.json',
		{ agent => 'mcp:zed/old', status => 'busy', team_id => 'ideteam', name => 'Oldie', last_seen => $now - 500, updated_at => $now - 500 });
	subs::agent_team_write_json_atomic("$common/agent-claims/peasants/" . sha1_hex('mcp:zed/running') . '.json',
		{ agent => 'mcp:zed/running', status => 'busy', team_id => 'ideteam', name => 'Runner', last_seen => $now - 500, updated_at => $now - 500 });
	subs::agent_name_set($common, 'mcp:zed/old', 'Oldie', now => $now - 7200, no_park => 1);
	subs::agent_team_running_mark($common, 'mcp:zed/running', tool => 'jawnos_run', now => $now - 100, count => 1);
	ok(subs::agent_team_agent_running_command($common, 'mcp:zed/running', now => $now),
		'a live command marker reads as running');
	ok(!subs::agent_team_agent_running_command($common, 'mcp:zed/old', now => $now),
		'no marker means not running');

	my ($retired, $err) = subs::agent_team_retire_stale($common, now => $now);
	ok(!$err && ref $retired eq 'ARRAY', 'retire answers') or diag($err // '');
	my @gone = sort map { $_->{'agent'} } @$retired;
	is_deeply(\@gone, ['mcp:zed/old'], 'only the stale, non-running IDE member is retired');
	my $after = roster_of($common, 'ideteam');
	ok(!$after->{'members'}{'mcp:zed/old'}, 'the stale IDE member leaves the roster');
	ok($after->{'members'}{'mcp:zed/running'}, 'a running IDE member stays');
	ok($after->{'members'}{'mcp:zed/fresh'}, 'a recently seen IDE member stays');
	ok($after->{'members'}{'coding-agent/old'}, 'a house Coding member inside one hour stays');
	ok(!-f "$common/agent-claims/peasants/" . sha1_hex('mcp:zed/old') . '.json',
		'the retired worker pool record is removed');
	ok(-f "$common/agent-claims/peasants/" . sha1_hex('mcp:zed/running') . '.json',
		'the running worker pool record stays');
	is(subs::agent_name_for($common, 'mcp:zed/old'), 'Oldie',
		'the walked-away agent keeps its name record and uuid mapping');
	my ($pruned) = subs::agent_name_prune($common, now => $now + 60);
	ok(!grep({ $_ eq 'Oldie' } @{ $pruned || [] }), 'the kept name survives the default prune');
}

# ---- a dead command marker does not keep a stale IDE member alive ------------
{
	my $common = fresh_board();
	subs::agent_team_create($common, id => 'deadcmd', leader => 'mcp:zed/lead');
	subs::agent_team_add_member($common, 'deadcmd', 'mcp:zed/deadcmd', role => 'worker');
	my $r = roster_of($common, 'deadcmd');
	$r->{'members'}{'mcp:zed/deadcmd'}{'last_seen'} = $now - 500;
	subs::agent_team_save($common, $r);
	subs::agent_team_running_mark($common, 'mcp:zed/deadcmd', tool => 'jawnos_run', now => $now - 500);
	my $p = subs::agent_team_running_path($common, 'mcp:zed/deadcmd');
	my $m = subs::agent_team_read_json($p);
	$m->{'pid'} = 999999;
	$m->{'updated'} = $now - 500;
	subs::agent_team_write_json_atomic($p, $m);
	ok(!subs::agent_team_agent_running_command($common, 'mcp:zed/deadcmd', now => $now),
		'a dead process with an old marker is not running');
	my ($retired) = subs::agent_team_retire_stale($common, now => $now);
	my @gone = map { $_->{'agent'} } @{ $retired || [] };
	ok((grep { $_ eq 'mcp:zed/deadcmd' } @gone), 'the stale member with a dead marker is retired');
}

# ---- assignment and leader cycle skip stale IDE members ----------------------
{
	my $common = fresh_board();
	subs::agent_team_create($common, id => 'skipteam', leader => 'mcp:zed/lead');
	subs::agent_team_add_member($common, 'skipteam', 'mcp:zed/stale', role => 'worker');
	subs::agent_team_add_member($common, 'skipteam', 'mcp:zed/live', role => 'worker');
	my $r = roster_of($common, 'skipteam');
	$r->{'members'}{'mcp:zed/stale'}{'last_seen'} = $now - 500;
	$r->{'members'}{'mcp:zed/stale'}{'loitering'} = 1;
	$r->{'members'}{'mcp:zed/live'}{'last_seen'} = $now - 10;
	$r->{'members'}{'mcp:zed/live'}{'loitering'} = 1;
	subs::agent_team_save($common, $r);
	subs::agent_team_write_json_atomic("$common/agent-claims/jobs/00001234.json",
		{ id => '00001234', title => 'Slice', status => 'open', labels => [], paths => [] });
	my ($as, $aerr) = subs::agent_team_assign_job($common, 'skipteam',
		from => 'mcp:zed/lead', worker => 'mcp:zed/stale', job => '00001234');
	ok(!$as && defined $aerr && $aerr =~ /stale/i, 'assign refuses a stale IDE worker')
		or diag($aerr // 'no error');
	my ($loit) = subs::agent_team_loitering_members($common, 'skipteam', now => $now);
	my @ids = map { $_->{'agent'} } @{ (ref $loit eq 'HASH' ? ($loit->{'loitering'} || []) : []) };
	is_deeply(\@ids, ['mcp:zed/live'], 'the leader cycle sees only the live loitering IDE member');
}

# ---- peasant reaper drops stale busy IDE pool records ------------------------
{
	my $common = fresh_board();
	subs::agent_team_write_json_atomic("$common/agent-claims/peasants/" . sha1_hex('mcp:zed/pool-old') . '.json',
		{ agent => 'mcp:zed/pool-old', status => 'busy', team_id => 'ghost', name => 'PoolOld', last_seen => $now - 500, updated_at => $now - 500 });
	subs::agent_team_write_json_atomic("$common/agent-claims/peasants/" . sha1_hex('mcp:zed/pool-fresh') . '.json',
		{ agent => 'mcp:zed/pool-fresh', status => 'busy', team_id => 'ghost', name => 'PoolFresh', last_seen => $now - 30, updated_at => $now - 30 });
	my ($expired) = subs::agent_peasant_reap_expired($common);
	my @e = map { $_->{'agent'} } @{ $expired || [] };
	is_deeply(\@e, ['mcp:zed/pool-old'], 'the stale busy IDE pool record is reaped');
	is(($expired->[0] || {})->{'reason'}, 'stale_ide', 'the reap reason is stale_ide');
	ok(!-f "$common/agent-claims/peasants/" . sha1_hex('mcp:zed/pool-old') . '.json',
		'the stale pool record file is removed');
	ok(-f "$common/agent-claims/peasants/" . sha1_hex('mcp:zed/pool-fresh') . '.json',
		'the fresh busy pool record stays');
}

# ---- source pins: MCP marks in-flight commands, Loader maps the new subs -----
{
	my $mcp = do { local $/; open(my $fh, '<', "$root/scripts/agent_write_mcp.pl") or die $!; <$fh> };
	like($mcp, qr/sub mcp_running_begin/, 'MCP begins a running marker per tool call');
	like($mcp, qr/sub mcp_running_end/, 'MCP clears the running marker when the call ends');
	like($mcp, qr/mcp_running_begin\(\$args, \$name\);/, 'call_tool begins the marker around call_tool_direct');
	my $loader = do { local $/; open(my $fh, '<', "$root/lib/JawnOS/Domain/Loader.pm") or die $!; <$fh> };
	like($loader, qr/agent_team_ide_stale_secs/, 'Loader maps agent_team_ide_stale_secs');
	like($loader, qr/agent_team_running_mark/, 'Loader maps agent_team_running_mark');
	like($loader, qr/agent_team_member_is_stale/, 'Loader maps agent_team_member_is_stale');
	my $doc = do { local $/; open(my $fh, '<', "$root/docs/agent-teams.md") or die $!; <$fh> };
	like($doc, qr/seven-minute|7-minute|seven minutes|7 minutes/i, 'docs describe the IDE stale window');
}

done_testing();

#!/usr/bin/perl
# suite: fresh-perl
# tests-for: lib/JawnOS/Domain/Peasantry.pm scripts/agent_teams.pl lib/JawnOS/Domain/Loader.pm lib/JawnOS/Controller/manager_intelligence.pm lib/JawnOS/Routes/manager_intelligence.pm public/js/manager/ide_agent.js perl/help/topics_apps.pl
# covers:    Peasantry S5 (board job 00000282, epic 00000276): drag/drop
#            conscription, reassignment and return on the merged Teams pill.
#            The domain move (peasantry -> team, team -> team, team ->
#            peasantry) changes the worker's team at once, notifies the new
#            leader, and a refusal leaves the worker untouched. The POST routes
#            92024-92027 and the delegated drag/keyboard JS are pinned here.
#            Marked fresh-perl: it spawns clean perl subprocesses like t/2181.

use strict;
use warnings;

use Cwd qw(abs_path);
use File::Path qw(make_path);
use File::Temp qw(tempdir);
use File::Slurp qw(read_file);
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

sub roster_of {
	my ($id) = @_;
	my ($rc, $d) = run_cli('roster', '--id', $id, '--json');
	return ($rc == 0 && $d && $d->{ok}) ? $d->{team} : undef;
}

sub member_agents {
	my ($team) = @_;
	return sort keys %{ (ref $team eq 'HASH' && ref $team->{members} eq 'HASH') ? $team->{members} : {} };
}

# ---- two teams and a parked peasant ----------------------------------------
my ($rc, $d, $err) = run_cli('create', '--leader', 'lead-a', '--root-job', '00000282', '--json');
is($rc, 0, 'create team A rc=0') or diag('stderr=' . $err);
my $ta = $d->{team}{id};
ok($ta, 'team A id');

($rc, $d, $err) = run_cli('create', '--leader', 'lead-b', '--json');
is($rc, 0, 'create team B rc=0') or diag('stderr=' . $err);
my $tb = $d->{team}{id};
ok($tb, 'team B id');

($rc, $d, $err) = run_cli('peasant', 'register', '--agent', 'p-move-1',
	'--character', 'squirrelly', '--model', '@box/qwen', '--thread', 'th-m', '--host', 'box', '--json');
is($rc, 0, 'register p-move-1 rc=0') or diag('stderr=' . $err);
is($d->{peasant}{status}, 'idle', 'p-move-1 parked idle');

# ---- peasantry -> team (assign) --------------------------------------------
($rc, $d, $err) = run_cli('peasant', 'move', '--agent', 'p-move-1', '--id', $ta,
	'--from', 'owner-1', '--json');
is($rc, 0, 'peasant move peasantry->team rc=0') or diag('stderr=' . $err . ' out=' . ($d ? $JSON->encode($d) : ''));
ok($d && $d->{ok}, 'assign move ok');
is($d->{peasant}{status}, 'busy', 'worker is busy after assign');
is($d->{peasant}{team_id}, $ta, 'pool record binds to team A');
is($d->{peasant}{character}, 'squirrelly', 'character preserved');
is($d->{team}{leader}, 'lead-a', 'leader preserved');
ok($d->{notified} && ($d->{notified}{type} // '') eq 'join', 'leader join note sent');
ok((grep { $_ eq 'p-move-1' } member_agents(roster_of($ta))), 'p-move-1 is on team A');
ok(!(grep { $_ eq 'p-move-1' } member_agents(roster_of($tb))), 'p-move-1 is not on team B yet');

# ---- team -> team (reassignment) -------------------------------------------
($rc, $d, $err) = run_cli('peasant', 'move', '--agent', 'p-move-1', '--id', $tb,
	'--from', 'owner-1', '--json');
is($rc, 0, 'peasant move team->team rc=0') or diag('stderr=' . $err . ' out=' . ($d ? $JSON->encode($d) : ''));
ok($d && $d->{ok}, 'reassign move ok');
is($d->{from_team}, $ta, 'move records the old team');
is($d->{peasant}{status}, 'busy', 'worker stays busy after reassignment');
is($d->{peasant}{team_id}, $tb, 'pool record now binds to team B');
ok($d->{notified} && ($d->{notified}{type} // '') eq 'join', 'new leader join note sent on reassign');
ok(!(grep { $_ eq 'p-move-1' } member_agents(roster_of($ta))), 'p-move-1 left team A');
ok((grep { $_ eq 'p-move-1' } member_agents(roster_of($tb))), 'p-move-1 joined team B');
is($d->{team}{leader}, 'lead-b', 'team B leader kept');

# ---- refusal leaves state unchanged ----------------------------------------
($rc, $d, $err) = run_cli('peasant', 'move', '--agent', 'p-move-1', '--id', $tb, '--from', 'owner-1', '--json');
is($rc, 1, 'moving to the same team is refused');
ok($d && !$d->{ok}, 'refusal reports not ok');
like($d->{error} // '', qr/already on team/, 'refusal names the current team');
ok((grep { $_ eq 'p-move-1' } member_agents(roster_of($tb))), 'refusal leaves the worker on its team');

($rc, $d, $err) = run_cli('peasant', 'move', '--agent', 'ghost-worker', '--id', $ta, '--from', 'owner-1', '--json');
is($rc, 1, 'moving an unknown worker is refused');
ok($d && !$d->{ok}, 'unknown worker move refused');
ok(!(grep { $_ eq 'ghost-worker' } member_agents(roster_of($ta))), 'no roster change on refusal');

# ---- team -> peasantry (return) --------------------------------------------
($rc, $d, $err) = run_cli('peasant', 'move', '--agent', 'p-move-1', '--id', 'peasantry',
	'--from', 'owner-1', '--json');
is($rc, 0, 'peasant move team->peasantry rc=0') or diag('stderr=' . $err . ' out=' . ($d ? $JSON->encode($d) : ''));
ok($d && $d->{ok}, 'return move ok');
is($d->{peasant}{status}, 'idle', 'worker is idle again in the pool');
ok(!defined $d->{peasant}{team_id}, 'pool record no longer bound to a team');
is($d->{peasant}{character}, 'squirrelly', 'character survives the return');
ok(!(grep { $_ eq 'p-move-1' } member_agents(roster_of($tb))), 'p-move-1 left team B');

# ---- routes + controller ---------------------------------------------------
my $routes = read_file("$root/lib/JawnOS/Routes/manager_intelligence.pm");
for my $row (
	[92024, 'claims/team/assign', 'action_92024'],
	[92025, 'claims/team/return', 'action_92025'],
	[92026, 'claims/team/move', 'action_92026'],
	[92027, 'claims/team/leader', 'action_92027'],
) {
	like($routes, qr/\[$row->[0], 'post', '\/manager\/intelligence\/\Q$row->[1]\E', '\Q$row->[2]\E'\]/,
		"route $row->[0] $row->[1] registered");
}

my $ctrl = read_file("$root/lib/JawnOS/Controller/manager_intelligence.pm");
like($ctrl, qr/sub action_92024\b/, 'assign controller action exists');
like($ctrl, qr/sub action_92025\b/, 'return controller action exists');
like($ctrl, qr/sub action_92026\b/, 'move controller action exists');
like($ctrl, qr/sub action_92027\b/, 'leader controller action exists');
like($ctrl, qr/agent_peasant_take\(/, 'assign calls the pool domain');
like($ctrl, qr/agent_peasant_return\(/, 'return calls the pool domain');
like($ctrl, qr/agent_peasant_move\(/, 'move calls the pool domain');
like($ctrl, qr/agent_team_set_leader\(/, 'leader calls the roster domain');
like($ctrl, qr/agent_claims => 'changed'/, 'team actions nudge the board websocket');

# ---- UI drag/drop + keyboard fallback --------------------------------------
my $js = read_file("$root/public/js/manager/ide_agent.js");
like($js, qr/ideTeamMove\(/, 'the JS has the move helper');
like($js, qr{/manager/intelligence/claims/team/move}, 'the JS POSTs the move route');
like($js, qr{/manager/intelligence/claims/team/assign}, 'the JS POSTs the assign route');
like($js, qr{/manager/intelligence/claims/team/return}, 'the JS POSTs the return route');
like($js, qr/ideTeamDropTargets\(/, 'the JS marks drop targets');
like($js, qr/dragstart/, 'the JS listens for dragstart');
like($js, qr/'drop'/, 'the JS handles drop');
like($js, qr/claim_team_sendto/, 'the JS adds the keyboard Send to fallback');
like($js, qr/ideTeamDragging \|\| ideTeamMoveBusy/, 'the poll is deferred while dragging or moving');
like($js, qr/is_pending/, 'the move updates the token optimistically');
like($js, qr/The move was refused/, 'a refusal rolls back and reports');

my $help = read_file("$root/perl/help/topics_apps.pl");
like($help, qr/Drag a character token from the peasantry into a team/, 'the help topic describes drag/drop');
like($help, qr/opens Send to for a team id or peasantry/, 'the help topic describes the keyboard fallback');

done_testing();

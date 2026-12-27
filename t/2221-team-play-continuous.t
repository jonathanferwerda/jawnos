#!/usr/bin/perl
# tests-for: lib/JawnOS/Domain/Intelligence.pm lib/JawnOS/Domain/AgentTeamsAssign.pm lib/JawnOS/Domain/Loader.pm lib/JawnOS/Controller/manager_intelligence.pm lib/JawnOS/Routes/manager_intelligence.pm perl/utility_jobs.pl templates/apps/intelligence/claim_board.html.ep templates/ide.html.ep public/js/manager/ide_agent.js perl/help/topics_apps.pl docs/agent-teams.md
# covers:    Continuous Play window (board job 00000429): a Play with minutes
#            sets the team's play window; the utility tick refills free slots
#            up to concurrency until the deadline; Stop clears the window.
#
# suite: fresh-perl
# The play helpers take the shared board lock; run in a clean interpreter.

use strict;
use warnings;
use utf8;

use Cwd qw(abs_path);
use File::Path qw(make_path);
use File::Slurp qw(read_file);
use File::Temp qw(tempdir);
use FindBin;
use JSON::PP ();
use Test::More;

my $root = abs_path("$FindBin::Bin/..");
chdir $root or die "cannot chdir to $root: $!";
require "$root/lib/JawnOS/Domain/Loader.pm";
require "$root/lib/JawnOS/Domain/AgentTeams.pm";
require "$root/lib/JawnOS/Domain/AgentTeamsAssign.pm";
require "$root/lib/JawnOS/Domain/Intelligence.pm";

my $JSON = JSON::PP->new->utf8->canonical;
my $common = tempdir(CLEANUP => 1);
my $base = "$common/agent-claims";
make_path("$base/jobs");

sub write_json {
	my ($path, $data) = @_;
	open(my $fh, '>:raw', $path) or die "cannot write $path: $!";
	print $fh $JSON->encode($data);
	close $fh;
	return $path;
}

for my $n (0 .. 4) {
	my $id = sprintf('%08d', 600 + $n);
	write_json("$base/jobs/$id.json", { id => $id, title => "job $n", status => 'open' });
}

subs::agent_team_create($common, id => 'cont', leader => 'lead-cont');
subs::agent_team_add_member($common, 'cont', 'worker-a', role => 'worker');
for my $n (0 .. 4) {
	my $id = sprintf('%08d', 600 + $n);
	my $r = subs::intelligence_claim_team_queue('cont', $id, common => $common);
	die "queue $id: " . ($r->{error} // '') unless $r->{ok};
}

# ---- play window set by minutes ---------------------------------------------
my @started;
GROW: {
	no warnings 'redefine';
	local *subs::intelligence_claim_thread_start = sub {
		my ($id, %o) = @_;
		push @started, $id;
		return { ok => 1, id => $id, conversation => 'slice-' . $id, host => 'local', run => 1, queued => 1 };
	};
	my $p = subs::intelligence_claim_team_play('cont', common => $common, concurrency => 2, minutes => 60);
	is($p->{ok}, 1, 'continuous play is ok') or diag($p->{error} // '');
	is($p->{minutes}, 60, 'the answer echoes the minutes');
	cmp_ok($p->{until}, '>', time() + 3000, 'the window deadline is in the future');
	is(scalar(@started), 2, 'two jobs started by the first press');
	my ($pw) = subs::agent_team_play_get($common, 'cont');
	ok($pw->{active}, 'the roster play window is active');
	is(int($pw->{concurrency}), 2, 'the window records the concurrency');
}

# ---- the tick refills a freed slot, stops at concurrency --------------------
@started = ();
CODES: {
	no warnings 'redefine';
	# First two runs still "live" (queued); later jobs start and are live too.
	local *subs::coding_run_current = sub {
		my ($conv) = @_;
		return { run => 1, state => 'active' } if $conv =~ /^slice-/;
		return { run => 0, state => 'none' };
	};
	local *subs::intelligence_claim_thread_start = sub {
		my ($id, %o) = @_;
		push @started, $id;
		return { ok => 1, id => $id, conversation => 'slice-' . $id, host => 'local', run => 1, queued => 1 };
	};
	my $t1 = subs::intelligence_team_play_tick(common => $common);
	is(ref $t1, 'HASH', 'the tick answered') or diag($t1 // '');
	is(scalar(@{ $t1->{filled} || [] }), 0, 'no slot is free while both runs are live');
	is(scalar(@started), 0, 'no job started by the tick');
}
FREE: {
	no warnings 'redefine';
	# Only job 00000600's run is live now; 00000601 finished.
	local *subs::coding_run_current = sub {
		my ($conv) = @_;
		return { run => 1, state => 'active' } if $conv eq 'slice-00000600';
		return { run => 1, state => 'finished' };
	};
	local *subs::intelligence_claim_thread_start = sub {
		my ($id, %o) = @_;
		push @started, $id;
		return { ok => 1, id => $id, conversation => 'slice-' . $id, host => 'local', run => 1, queued => 1 };
	};
	my $t2 = subs::intelligence_team_play_tick(common => $common);
	is(scalar(@{ $t2->{filled} || [] }), 1, 'the tick refilled the team');
	is($t2->{filled}[0]{slots}, 1, 'one slot was free');
	is(scalar(@started), 1, 'one next queued job started');
	is($started[0], '00000602', 'the next queued job in order started');
}

# ---- an expired window stops: no new job starts ------------------------------
@started = ();
EXPIRED: {
	no warnings 'redefine';
	local *subs::coding_run_current = sub { return { run => 1, state => 'finished' } };
	local *subs::intelligence_claim_thread_start = sub {
		my ($id, %o) = @_;
		push @started, $id;
		return { ok => 1, id => $id, conversation => 'slice-' . $id, host => 'local', run => 1, queued => 1 };
	};
	my $t3 = subs::intelligence_team_play_tick(common => $common, now => time() + 100000);
	is(scalar(@{ $t3->{stopped} || [] }), 1, 'the expired window was cleared');
	my ($pw) = subs::agent_team_play_get($common, 'cont');
	ok(!$pw->{active}, 'the play window is no longer active');
	is(scalar(@started), 0, 'no job started after the deadline');
	is(scalar(@{ $t3->{filled} || [] }), 0, 'the tick filled nothing');
}

# ---- plain play clears the window; stop clears it at once --------------------
STOP: {
	no warnings 'redefine';
	local *subs::intelligence_claim_thread_start = sub {
		return { ok => 1, id => $_[0], conversation => 'slice-' . $_[0], host => 'local', run => 1, queued => 1 };
	};
	subs::intelligence_claim_team_play('cont', common => $common, concurrency => 1, minutes => 30);
	my ($pw) = subs::agent_team_play_get($common, 'cont');
	ok($pw->{active}, 'a new window is active');
	my $st = subs::intelligence_claim_team_stop('cont', common => $common);
	is($st->{ok}, 1, 'stop is ok');
	my ($pw2) = subs::agent_team_play_get($common, 'cont');
	ok(!$pw2->{active}, 'stop cleared the window');
	subs::intelligence_claim_team_play('cont', common => $common, concurrency => 1, minutes => 30);
	subs::intelligence_claim_team_play('cont', common => $common, concurrency => 1);
	my ($pw3) = subs::agent_team_play_get($common, 'cont');
	ok(!$pw3->{active}, 'a plain play without minutes clears the window');
}

# ---- wiring pins -------------------------------------------------------------
my $routes = read_file("$root/lib/JawnOS/Routes/manager_intelligence.pm");
like($routes, qr/\[\s*92040\s*,\s*'post'\s*,\s*'\/manager\/intelligence\/claims\/team\/stop'\s*,\s*'action_92040'\s*\]/,
	'the stop route is 92040 POST /manager/intelligence/claims/team/stop');
my $controller = read_file("$root/lib/JawnOS/Controller/manager_intelligence.pm");
like($controller, qr/sub\s+action_92040\b/, 'the controller defines the stop action');
like($controller, qr/intelligence_claim_team_stop/, 'the stop action calls intelligence_claim_team_stop');
like($controller, qr/\$c->param\('minutes'\)/, 'the play action reads the minutes param');
my $intel = read_file("$root/lib/JawnOS/Domain/Intelligence.pm");
like($intel, qr/sub intelligence_team_play_tick\b/, 'Intelligence.pm defines intelligence_team_play_tick');
like($intel, qr/sub intelligence_claim_team_stop\b/, 'Intelligence.pm defines intelligence_claim_team_stop');
like($intel, qr/agent_team_play_set/, 'the play window is stored on the roster');
like($intel, qr/play => deletion|play => \(ref \$t->\{'play'\}/, 'the shaped team carries its play window');
my $assign = read_file("$root/lib/JawnOS/Domain/AgentTeamsAssign.pm");
like($assign, qr/sub agent_team_play_get\b/, 'AgentTeamsAssign.pm defines agent_team_play_get');
like($assign, qr/sub agent_team_play_set\b/, 'AgentTeamsAssign.pm defines agent_team_play_set');
my $loader = read_file("$root/lib/JawnOS/Domain/Loader.pm");
like($loader, qr/intelligence_team_play_tick/, 'Loader maps intelligence_team_play_tick');
like($loader, qr/agent_team_play_set/, 'Loader maps agent_team_play_set');
my $utility = read_file("$root/perl/utility_jobs.pl");
like($utility, qr/intelligence_team_play_tick/, 'the utility tick calls intelligence_team_play_tick');
my $board = read_file("$root/templates/apps/intelligence/claim_board.html.ep");
like($board, qr/claim_team_play_minutes/, 'the team card has a minutes input');
like($board, qr/claim_team_stop/, 'the team card has a Stop button when playing');
like($board, qr/data-team-playing="1"/, 'a playing team is marked');
my $js = read_file("$root/public/js/manager/ide_agent.js");
like($js, qr/claim_team_play_minutes/, 'the JS reads the minutes input');
like($js, qr/data\.minutes = mins/, 'the Play POST carries the minutes when set');
like($js, qr{/manager/intelligence/claims/team/stop}, 'the JS posts the stop route');
my $ide = read_file("$root/templates/ide.html.ep");
like($ide, qr/\.claim_team_play_minutes\b/, 'the IDE styles the minutes input');
like($ide, qr/\.claim_team_stop\b/, 'the IDE styles the Stop button');
my $help = read_file("$root/perl/help/topics_apps.pl");
like($help, qr/'Minutes'/, 'the help topic lists the Minutes control');
like($help, qr/continuous Play window/, 'the help topic describes the continuous window');
my $docs = read_file("$root/docs/agent-teams.md");
like($docs, qr/intelligence_team_play_tick/, 'docs/agent-teams.md records intelligence_team_play_tick');

done_testing();

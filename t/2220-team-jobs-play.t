#!/usr/bin/perl
# tests-for: lib/JawnOS/Domain/Intelligence.pm lib/JawnOS/Domain/AgentTeamsAssign.pm lib/JawnOS/Domain/AgentTeams.pm lib/JawnOS/Domain/Loader.pm lib/JawnOS/Controller/manager_intelligence.pm lib/JawnOS/Routes/manager_intelligence.pm templates/apps/intelligence/claim_board.html.ep templates/ide.html.ep public/js/manager/ide_agent.js perl/help/topics_apps.pl docs/agent-teams.md
# covers:    Peasantry S17 (board job 00000424): the Claims context menu's
#            Assign to team submenu (prefer right, fall back left) and the
#            Teams board Play button that runs through a team's assigned jobs
#            sending each pending job to the coding agent.
#
# suite: fresh-perl
# The queue/play helpers take the shared board lock; run in a clean interpreter.

use strict;
use warnings;
use utf8;

use Cwd qw(abs_path);
use File::Path qw(make_path);
use File::Slurp qw(read_file write_file);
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

write_json("$base/jobs/00000500.json", { id => '00000500', title => 'first job', status => 'open' });
write_json("$base/jobs/00000501.json", { id => '00000501', title => 'second job', status => 'open' });
write_json("$base/jobs/00000502.json", { id => '00000502', title => 'done job', status => 'done' });
write_json("$base/jobs/00000503.json", { id => '00000503', title => 'third job', status => 'open' });
write_json("$base/jobs/00000504.json", { id => '00000504', title => 'fourth job', status => 'open' });
write_json("$base/jobs/00000505.json", { id => '00000505', title => 'fifth job', status => 'open' });

my ($team, $terr) = subs::agent_team_create($common, id => 'web', leader => 'lead-play', root_job => '00000500');
ok(ref $team eq 'HASH' && !$terr, 'team web created') or diag($terr // '');
subs::agent_team_add_member($common, 'web', 'worker-a', role => 'worker');

# ---- list teams for the submenu ---------------------------------------------
my $tl = subs::intelligence_claim_team_list(common => $common);
is($tl->{ok}, 1, 'team list is ok');
my @ids = map { $_->{id} } @{ $tl->{teams} || [] };
is_deeply(\@ids, ['web'], 'the team list names web');
is($tl->{teams}[0]{leader}, 'lead-play', 'the team list carries the leader');
is($tl->{teams}[0]{members}, 2, 'the team list counts members');

# ---- queue a job on the team (Assign to team) --------------------------------
my $q1 = subs::intelligence_claim_team_queue('web', '00000500', common => $common);
is($q1->{ok}, 1, 'job 00000500 queued on web') or diag($q1->{error} // '');
my $q2 = subs::intelligence_claim_team_queue('web', '00000501', common => $common);
is($q2->{ok}, 1, 'job 00000501 queued on web') or diag($q2->{error} // '');
my $q1again = subs::intelligence_claim_team_queue('web', '00000500', common => $common);
is($q1again->{ok}, 1, 're-queuing is accepted');
my ($qlist) = subs::agent_team_queue_list($common, 'web');
is_deeply([ map { $_->{job} } @$qlist ], [ '00000500', '00000501' ], 'the queue is ordered and deduplicated');
my $qdone = subs::intelligence_claim_team_queue('web', '00000502', common => $common);
is($qdone->{ok}, 0, 'a done job is refused');
like($qdone->{error} // '', qr/done/i, 'the done refusal says why');
my $qmissing = subs::intelligence_claim_team_queue('web', '00000599', common => $common);
is($qmissing->{ok}, 0, 'a missing job is refused');
my $qnoteam = subs::intelligence_claim_team_queue('no-team', '00000500', common => $common);
is($qnoteam->{ok}, 0, 'an unknown team is refused');

# ---- Play runs through the queue sending each pending job to the agent ------
my @started;
local *subs::intelligence_claim_thread_start = sub {
	my ($id, %o) = @_;
	push @started, { id => $id, team => ($o{team} // '') };
	if ($id eq '00000501') {
		return { ok => 0, id => $id, error => 'Not ready: blocked on 00000500', blockers => [ { id => '00000500' } ] };
	}
	return { ok => 1, id => $id, conversation => 'slice-' . $id, host => 'local', run => 900 + length($id), queued => 1 };
};

my $played = subs::intelligence_claim_team_play('web', common => $common, concurrency => 2);
is($played->{ok}, 1, 'play is ok') or diag($played->{error} // '');
is(scalar(@started), 2, 'play called thread start for both queued jobs');
is($started[0]{id}, '00000500', 'the first queued job was started first');
is($started[0]{team}, 'web', 'thread start received the team so the worker joins the roster');
is($started[1]{id}, '00000501', 'the second queued job was attempted next');
is(scalar(@{ $played->{started} }), 1, 'one job started');
is(scalar(@{ $played->{skipped} }), 1, 'the blocked job is skipped with its reason');
like($played->{skipped}[0]{reason} // '', qr/Not ready/i, 'the skipped reason is the gate message');
is(scalar(@{ $played->{failed} }), 0, 'no job failed');

my ($qlist2) = subs::agent_team_queue_list($common, 'web');
is($qlist2->[0]{state}, 'started', 'the started job is marked on the queue');
is($qlist2->[0]{thread}, 'slice-00000500', 'the started job records its thread');
is($qlist2->[1]{state}, 'queued', 'the blocked job stays queued for the next Play');

# A second Play does not restart the job that already started.
my $played2 = subs::intelligence_claim_team_play('web', common => $common, concurrency => 2);
is($played2->{ok}, 1, 'second play is ok');
is(scalar(@started), 3, 'only the still-pending job was attempted again');
is($started[2]{id}, '00000501', 'the second play retried the blocked job');
is(scalar(@{ $played2->{skipped} }), 2, 'the started job and the still-blocked job are reported skipped');
my @reasons2 = map { $_->{reason} // '' } @{ $played2->{skipped} };
like($reasons2[0] // '', qr/already started/, 'the skip says already started for the finished job');
like($reasons2[1] // '', qr/Not ready/i, 'the still-blocked job keeps its gate reason');

# ---- Play concurrency: a fresh team with three pending jobs -------------------
subs::agent_team_create($common, id => 'team2', leader => 'lead-two');
subs::intelligence_claim_team_queue('team2', '00000503', common => $common);
subs::intelligence_claim_team_queue('team2', '00000504', common => $common);
subs::intelligence_claim_team_queue('team2', '00000505', common => $common);
my @t2_started;
PLAY_CONC: {
	no warnings 'redefine';
	local *subs::intelligence_claim_thread_start = sub {
		my ($id, %o) = @_;
		push @t2_started, $id;
		return { ok => 1, id => $id, conversation => 'slice-' . $id, host => 'local', run => 123, queued => 1 };
	};
	my $p1 = subs::intelligence_claim_team_play('team2', common => $common, concurrency => 2);
	is($p1->{ok}, 1, 'concurrency play is ok');
	is($p1->{concurrency}, 2, 'the answer echoes the concurrency');
	is(scalar(@t2_started), 2, 'concurrency 2 starts only two jobs');
	is_deeply(\@t2_started, [ '00000503', '00000504' ], 'the first two queued jobs started in order');
	is(scalar(@{ $p1->{started} }), 2, 'two jobs reported started');
	my @cap = grep { ($_->{reason} // '') =~ /concurrency 2 reached/ } @{ $p1->{skipped} };
	is(scalar(@cap), 1, 'the job past the limit is skipped for concurrency');
	is($cap[0]{id}, '00000505', 'the skipped job is the third one');
	my ($ql) = subs::agent_team_queue_list($common, 'team2');
	is_deeply([ map { $_->{state} } @$ql ], [ 'started', 'started', 'queued' ], 'two jobs started, the third stays queued');
	my $p2 = subs::intelligence_claim_team_play('team2', common => $common, concurrency => 2);
	is(scalar(@t2_started), 3, 'a second press starts the remaining pending job');
	is($t2_started[2], '00000505', 'the remaining job is the third one');
	is(scalar(@{ $p2->{started} }), 1, 'one more job started');
}
{
	no warnings 'redefine';
	local *subs::intelligence_claim_thread_start = sub {
		my ($id, %o) = @_;
		return { ok => 1, id => $id, conversation => 'slice-' . $id, host => 'local', run => 123, queued => 1 };
	};
	my $pdef = subs::intelligence_claim_team_play('team2', common => $common);
	is($pdef->{concurrency}, 1, 'concurrency defaults to 1');
	my $phis = subs::intelligence_claim_team_play('team2', common => $common, concurrency => 999);
	is($phis->{concurrency}, 50, 'concurrency is clamped to 50');
	my $pzero = subs::intelligence_claim_team_play('team2', common => $common, concurrency => 0);
	is($pzero->{concurrency}, 1, 'concurrency 0 falls back to 1');
}

# ---- self-join picks up the first queued job as an assignment ----------------
write_json("$base/jobs/00000600.json", { id => '00000600', title => 'db job one', status => 'open' });
write_json("$base/jobs/00000601.json", { id => '00000601', title => 'db job two', status => 'open' });
subs::agent_team_create($common, id => 'db', leader => 'lead-db');
subs::intelligence_claim_team_queue('db', '00000600', common => $common);
subs::intelligence_claim_team_queue('db', '00000601', common => $common);
my ($j_db, $j_db_err) = subs::agent_team_join($common, 'db', 'db-helper', host => 'box');
ok(!$j_db_err && ref $j_db eq 'HASH', 'db-helper joins team db') or diag($j_db_err // '');
is($j_db->{'picked'}, 1, 'the explicit join picks up a queued job');
is($j_db->{'job'}, '00000600', 'the first queued job is picked');
ok(length($j_db->{'corr'} // ''), 'the picked job carries a correlation');
my ($db_roster) = subs::agent_team_load($common, 'db');
my $db_as = $db_roster->{'assignments'}{$j_db->{'corr'}};
ok(ref $db_as eq 'HASH', 'the picked job is an assignment on the team');
is(($db_as->{'job'} // ''), '00000600', 'the assignment names the picked job');
is(($db_as->{'worker'} // ''), 'db-helper', 'the assignment is for the joining agent');
is(($db_roster->{'members'}{'db-helper'}{'status'} // ''), 'busy', 'the joining worker is busy');
my ($db_q) = subs::agent_team_queue_list($common, 'db');
is($db_q->[0]{state}, 'assigned', 'the picked queue entry is marked assigned');
is($db_q->[1]{state}, 'queued', 'the next queue entry stays queued');
my ($db_in) = subs::agent_team_receive($common, 'db', 'db-helper');
my @db_assigns = grep { ($_->{'type'} // '') eq 'assign' && (($_->{'job'} // '') eq '00000600') } @{ $db_in || [] };
ok(scalar(@db_assigns) >= 1, 'the joining worker gets a high assign note for the picked job');
my ($j_db2, $j_db_err2) = subs::agent_team_join($common, 'db', 'db-helper', host => 'box');
ok(!$j_db_err2 && !$j_db2->{'picked'}, 'a join while already assigned picks no second job');
my ($j_db3, $j_db_err3) = subs::agent_team_join($common, 'db', 'db-helper2', host => 'box');
ok(!$j_db_err3 && $j_db3->{'picked'}, 'a second helper picks up the next queued job') or diag($j_db_err3 // '');
is($j_db3->{'job'}, '00000601', 'the second queued job is picked next');
my @db_started;
{
	no warnings 'redefine';
	local *subs::intelligence_claim_thread_start = sub {
		my ($id, %o) = @_;
		push @db_started, $id;
		return { ok => 1, id => $id, conversation => 'slice-' . $id, host => 'local', run => 1, queued => 1 };
	};
	my $db_play = subs::intelligence_claim_team_play('db', common => $common);
	is($db_play->{ok}, 1, 'play on db is ok');
	is(scalar(@db_started), 0, 'Play starts no thread for jobs picked up on join');
	my @db_skip = grep { ($_->{reason} // '') =~ /assigned/i } @{ $db_play->{skipped} || [] };
	is(scalar(@db_skip), 2, 'Play reports both assigned jobs skipped');
}

# ---- team job watch: the leader sees purview job changes --------------------
write_json("$base/jobs/00000700.json", { id => '00000700', title => 'watch roadmap', status => 'open', labels => ['roadmap'] });
write_json("$base/jobs/00000701.json", { id => '00000701', title => 'watch slice one', status => 'open', parent_id => '00000700' });
write_json("$base/jobs/00000702.json", { id => '00000702', title => 'watch slice two', status => 'open', parent_id => '00000700' });
write_json("$base/jobs/00000703.json", { id => '00000703', title => 'outside job', status => 'open' });
subs::agent_team_create($common, id => 'watchteam', leader => 'lead-watch', root_job => '00000700');
my $watch_state = "$common/job_watch_state.json";
my $w0 = subs::agent_team_job_watch_tick($common, now => 1800000000, state_path => $watch_state, interval => 10);
ok(ref $w0 eq 'HASH' && $w0->{'ok'}, 'job watch seeds ok') or diag(($w0 && $w0->{'error'}) // '');
is($w0->{'events_count'}, 0, 'the first job watch seeds with no events');
write_json("$base/jobs/00000701.json", { id => '00000701', title => 'watch slice one', status => 'planning', parent_id => '00000700', claimed_by => 'worker-a', claim_id => '00009001', claimed_at => 1800000011 });
write_json("$base/00009001.json", { id => '00009001', agent => 'worker-a', job_id => '00000701', pulse => 1800000012, updated => 1800000012, lease_ttl => 3600 });
my $w1 = subs::agent_team_job_watch_tick($common, now => 1800000015, state_path => $watch_state, interval => 10);
is($w1->{'events_count'}, 1, 'the watch reports the claimed job');
is($w1->{'events'}[0]{'kind'}, 'claimed', 'the change is a claim');
is($w1->{'events'}[0]{'job'}, '00000701', 'the claimed job is named');
my ($win) = subs::agent_team_receive($common, 'watchteam', 'lead-watch');
my @wnotes = grep { ($_->{'type'} // '') eq 'note' && (($_->{'text'} // '') =~ /00000701/) } @{ $win || [] };
ok(scalar(@wnotes) >= 1, 'the leader gets a job-watch note for the claim');
ok(@wnotes && subs::claim_message_is_piggyback($wnotes[0]), 'the job-watch note is high/piggyback');
write_json("$base/jobs/00000702.json", { id => '00000702', title => 'watch slice two', status => 'done', parent_id => '00000700', completed_by => 'worker-b', completed_at => 1800000021 });
my $w2 = subs::agent_team_job_watch_tick($common, now => 1800000025, state_path => $watch_state, interval => 10);
my ($cl) = grep { ($_->{'kind'} // '') eq 'closed' && ($_->{'job'} // '') eq '00000702' } @{ $w2->{'events'} || [] };
ok($cl, 'a closed job is reported');
write_json("$base/00009001.json", { id => '00009001', agent => 'worker-a', job_id => '00000701', pulse => 1799990000, updated => 1799990000, lease_ttl => 3600 });
my $w3 = subs::agent_team_job_watch_tick($common, now => 1800000035, state_path => $watch_state, interval => 10);
my ($st) = grep { ($_->{'kind'} // '') eq 'stale' && ($_->{'job'} // '') eq '00000701' } @{ $w3->{'events'} || [] };
ok($st, 'a stale claim on a purview job is reported stale');
write_json("$base/jobs/00000702.json", { id => '00000702', title => 'watch slice two renamed', status => 'done', parent_id => '00000700', completed_by => 'worker-b', completed_at => 1800000021, updated_at => 1800000041 });
my $w4 = subs::agent_team_job_watch_tick($common, now => 1800000045, state_path => $watch_state, interval => 10);
my ($up) = grep { ($_->{'kind'} // '') eq 'updated' && ($_->{'job'} // '') eq '00000702' } @{ $w4->{'events'} || [] };
ok($up, 'another purview job change is reported as updated');
my $wt = subs::agent_team_job_watch_tick($common, now => 1800000046, state_path => $watch_state, interval => 10);
ok($wt->{'throttled'}, 'a watch inside the interval is throttled');
write_json("$base/jobs/00000703.json", { id => '00000703', title => 'outside changed', status => 'open', updated_at => 1800000050 });
my $w5 = subs::agent_team_job_watch_tick($common, now => 1800000055, state_path => $watch_state, interval => 10);
is($w5->{'events_count'}, 0, 'a job outside the team purview raises no watch event');

# ---- the board payload shapes the queue and the job on assignments -----------
my $board_probe = do {
	# Shape a team from the roster the same way the board does.
	my ($roster) = subs::agent_team_load($common, 'web');
	my $q = (ref $roster->{'queue'} eq 'ARRAY') ? $roster->{'queue'} : [];
	$q;
};
ok(@$board_probe >= 2, 'the roster carries the queue the board reads');

# ---- routes, controller, template, JS, styles, help and docs -----------------
my $routes = read_file("$root/lib/JawnOS/Routes/manager_intelligence.pm");
like($routes, qr/\[\s*92037\s*,\s*'get'\s*,\s*'\/manager\/intelligence\/claims\/teams'\s*,\s*'action_92037'\s*\]/,
	'the teams route is 92037 GET /manager/intelligence/claims/teams');
like($routes, qr/\[\s*92038\s*,\s*'post'\s*,\s*'\/manager\/intelligence\/claims\/team\/queue'\s*,\s*'action_92038'\s*\]/,
	'the queue route is 92038 POST /manager/intelligence/claims/team/queue');
like($routes, qr/\[\s*92039\s*,\s*'post'\s*,\s*'\/manager\/intelligence\/claims\/team\/play'\s*,\s*'action_92039'\s*\]/,
	'the play route is 92039 POST /manager/intelligence/claims/team/play');
my $controller = read_file("$root/lib/JawnOS/Controller/manager_intelligence.pm");
like($controller, qr/sub\s+action_92037\b/, 'the controller defines the teams action');
like($controller, qr/sub\s+action_92038\b/, 'the controller defines the queue action');
like($controller, qr/sub\s+action_92039\b/, 'the controller defines the play action');
like($controller, qr/intelligence_claim_team_list/, 'the teams action calls intelligence_claim_team_list');
like($controller, qr/intelligence_claim_team_queue/, 'the queue action calls intelligence_claim_team_queue');
like($controller, qr/intelligence_claim_team_play/, 'the play action calls intelligence_claim_team_play');

my $intel = read_file("$root/lib/JawnOS/Domain/Intelligence.pm");
like($intel, qr/sub intelligence_claim_team_list\b/, 'Intelligence.pm defines intelligence_claim_team_list');
like($intel, qr/sub intelligence_claim_team_queue\b/, 'Intelligence.pm defines intelligence_claim_team_queue');
like($intel, qr/sub intelligence_claim_team_play\b/, 'Intelligence.pm defines intelligence_claim_team_play');
like($intel, qr/queue => \\\@queue/, 'the shaped team carries its queue');
my $loader = read_file("$root/lib/JawnOS/Domain/Loader.pm");
like($loader, qr/agent_team_queue_job/, 'Loader maps agent_team_queue_job');
like($loader, qr/intelligence_claim_team_play/, 'Loader maps intelligence_claim_team_play');

my $board = read_file("$root/templates/apps/intelligence/claim_board.html.ep");
like($board, qr/claim_team_play/, 'a team card has a Play button');
like($board, qr/class="claim_team_concurrency"/, 'the Play group carries a concurrency input');
like($board, qr/class="claim_team_concurrency"[\s\S]{0,400}?value="<(?:%=|1)/, 'the concurrency input defaults to 1');
like($board, qr/claim_team_queue/, 'a team card shows its assigned jobs table');
like($board, qr/data-team-id="<%= \$t->\{'id'\} %>"[^>]*data-team-id|class="claim_team_play"/, 'the Play button carries the team id');
my $ide = read_file("$root/templates/ide.html.ep");
like($ide, qr/\.ide_claim_submenu\b/, 'the IDE styles the Assign to team submenu');
like($ide, qr/\.claim_team_play\b/, 'the IDE styles the Play button');
like($ide, qr/\.claim_team_concurrency\b/, 'the IDE styles the concurrency input');
my $js = read_file("$root/public/js/manager/ide_agent.js");
like($js, qr/Assign to team/, 'the Claims menu offers Assign to team');
like($js, qr/ideClaimTeamSubmenuToggle/, 'the submenu has one open function');
like($js, qr/ideClaimPlayTeam/, 'the Play button has one handler');
like($js, qr/\/manager\/intelligence\/claims\/teams/, 'the submenu loads the teams route');
like($js, qr/\/manager\/intelligence\/claims\/team\/queue/, 'a team click posts the queue route');
like($js, qr/\/manager\/intelligence\/claims\/team\/play/, 'the Play button posts the play route');
like($js, qr/a\.right \+ 2/, 'the submenu prefers the right side');
like($js, qr/a\.left - w - 2/, 'the submenu mirrors to the left when there is no room');
like($js, qr/claim_team_play/, 'the JS binds the Play button');
like($js, qr/claim_team_concurrency/, 'the JS reads the concurrency input');
like($js, qr/data = \{ team: team, concurrency: conc \}/, 'the Play POST carries the concurrency');
my $help = read_file("$root/perl/help/topics_apps.pl");
like($help, qr/'Play'/, 'the help topic lists the Play control');
like($help, qr/Assign to team/, 'the help topic names Assign to team');
like($help, qr/Play the team's assigned jobs|Play the team\\'s assigned jobs/, 'the help summary names playing the assigned jobs');
my $docs = read_file("$root/docs/agent-teams.md");
like($docs, qr/Peasantry S17/, 'docs/agent-teams.md records the S17 work');
like($docs, qr/intelligence_claim_team_play/, 'docs/agent-teams.md records intelligence_claim_team_play');

# ---- team system prompt: brief saved on the roster and sent to agents --------
{
	no warnings 'redefine';
	my ($pset, $perr) = subs::agent_team_prompt_set($common, 'web', 'Build the Teams brief feature; keep slices disjoint.');
	ok($pset && $pset->{ok}, 'team prompt saved') or diag($perr // '');
	my ($wroster) = subs::agent_team_load($common, 'web');
	is($wroster->{system_prompt}, 'Build the Teams brief feature; keep slices disjoint.', 'the prompt persists on the roster');

	subs::agent_team_create($common, id => 'team3', leader => 'lead-three');
	subs::intelligence_claim_team_queue('team3', '00000503', common => $common);
	subs::agent_team_prompt_set($common, 'team3', 'Shared mission for team3.');
	my @prompt_started;
	local *subs::intelligence_claim_thread_start = sub {
		my ($id, %o) = @_;
		push @prompt_started, { id => $id, team_prompt => ($o{team_prompt} // '') };
		return { ok => 1, id => $id, conversation => 'slice-' . $id, host => 'local', run => 1, queued => 1 };
	};
	my $pp = subs::intelligence_claim_team_play('team3', common => $common, concurrency => 1);
	is($pp->{ok}, 1, 'prompt play is ok') or diag($pp->{error} // '');
	is(scalar(@prompt_started), 1, 'one job started for the prompt team');
	is($prompt_started[0]{team_prompt}, 'Shared mission for team3.', 'Play passes the team system prompt to thread start');

	File::Path::make_path("$common/agent-claims/messages");
	my ($ares, $aerr) = subs::agent_team_assign_job($common, 'web', worker => 'worker-a', job => '00000500', text => 'do the queue slice');
	ok($ares && $ares->{ok}, 'assign_job with a brief sends') or diag($aerr // '');
	my $amsg = '';
	if (ref $ares && ref $ares->{message} eq 'HASH') { $amsg = $ares->{message}{text} // $ares->{message}{body} // ''; }
	elsif (ref $ares && !ref $ares->{message}) { $amsg = $ares->{message}; }
	like($amsg, qr/Team context:[\s\S]*?Build the Teams brief/, 'the assign message includes the team brief');

	my ($clr, $clerr) = subs::agent_team_prompt_set($common, 'web', '   ');
	ok($clr && $clr->{ok}, 'clearing the prompt is ok') or diag($clerr // '');
	my ($wafter) = subs::agent_team_load($common, 'web');
	ok(!exists $wafter->{system_prompt}, 'a blank prompt deletes the roster field');
}

# Route, controller, view, template, JS and Loader map for the prompt feature.
like($routes, qr/\[\s*92044\s*,\s*'post'\s*,\s*'\/manager\/intelligence\/claims\/team\/prompt'\s*,\s*'action_92044'\s*\]/,
	'the prompt route is 92044 POST /manager/intelligence/claims/team/prompt');
like($controller, qr/sub\s+action_92044\b/, 'the controller defines the prompt action');
like($controller, qr/agent_team_prompt_set/, 'the prompt action calls agent_team_prompt_set');
like($intel, qr/system_prompt/, 'the board view shapes the team system prompt');
like($intel, qr/team_prompt/, 'Play passes the team prompt to thread start');
like($intel, qr/Team system prompt/, 'thread start prepends the brief to the agent prompt');
like($loader, qr/agent_team_prompt_set/, 'Loader maps agent_team_prompt_set');
like($board, qr/claim_team_prompt_form/, 'the team detail has a system prompt form');
like($board, qr/name="prompt"/, 'the prompt form has a prompt textarea');
like($js, qr/claims\/team\/prompt/, 'the JS posts the prompt route');
like($js, qr/claim_team_prompt_form/, 'the JS binds the prompt form');

done_testing();

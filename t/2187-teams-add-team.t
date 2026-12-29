# tests-for: lib/JawnOS/Controller/manager_intelligence.pm lib/JawnOS/Routes/manager_intelligence.pm lib/JawnOS/Domain/AgentTeams.pm templates/apps/intelligence/claim_board.html.ep public/js/manager/ide_agent.js perl/help/topics_apps.pl
# covers:    Peasantry S7 (board job 00000306, epic 00000276): Add team from
#            the merged Teams pill - the domain create with an optional id,
#            root job and task, duplicate refusal, leaderless creation and
#            taking the lead, the POST /claims/team/create route (action
#            92029) and the inline form/JS.

use strict;
use warnings;
use utf8;

use FindBin;
use lib "$FindBin::Bin/../lib";
use File::Path qw(make_path);
use File::Slurp qw(read_file);
use File::Temp qw(tempdir);
use Test::More;

my $root = "$FindBin::Bin/..";
chdir $root or die "cannot chdir to $root: $!";

require JawnOS::Domain::Loader;
require JawnOS::Domain::AgentTeams;

my $common = tempdir(CLEANUP => 1);
make_path("$common/agent-claims");

my ($team, $err) = subs::agent_team_create($common, id => '00007701', leader => 'lead-7', root_job => '00000306', task => 'peasantry-s7');
ok(ref $team eq 'HASH' && !$err, 'a team is created with the board form fields') or diag($err // '');
is($team->{'id'}, '00007701', 'the explicit team id is used');
is($team->{'leader'}, 'lead-7', 'the leader is set');
is($team->{'root_job'}, '00000306', 'the root job is carried');
is($team->{'task'}, 'peasantry-s7', 'the task is carried');
ok($team->{'members'}{'lead-7'}, 'the leader joins the roster');

my ($dup, $dup_err) = subs::agent_team_create($common, id => '00007701', leader => 'lead-8');
ok(!$dup && $dup_err, 'a duplicate team id is refused');
like($dup_err // '', qr/already exists/, 'the duplicate refusal names the team');

my ($reuse, $reuse_err) = subs::agent_team_create($common, id => '00007701', leader => 'lead-9', if_missing => 1);
ok(ref $reuse eq 'HASH' && !$reuse_err, 'if_missing returns the existing team') or diag($reuse_err // '');
is($reuse->{'leader'}, 'lead-7', 'if_missing keeps the existing leader');
ok($reuse->{'reused'}, 'the reused team says it was reused');

my ($bad, $bad_err) = subs::agent_team_create($common, id => '00007702');
ok(ref $bad eq 'HASH' && !$bad_err, 'a team without a leader is created leaderless') or diag($bad_err // '');
is($bad->{'leader'}, '', 'the leaderless team has no leader');
is_deeply($bad->{'members'}, {}, 'the leaderless team starts with an empty roster');
my ($taken, $taken_err) = subs::agent_team_set_leader($common, '00007702', 'db-taker');
ok(ref $taken eq 'HASH' && !$taken_err, 'an agent can take the lead on a leaderless team') or diag($taken_err // '');
is($taken->{'leader'}, 'db-taker', 'the taker holds the leader seat');
is($taken->{'members'}{'db-taker'}{'role'}, 'leader', 'the taker is added to the roster as leader');
is($taken->{'members'}{'db-taker'}{'status'}, 'joined', 'the new leader member is joined');

my $routes = read_file("$root/lib/JawnOS/Routes/manager_intelligence.pm");
my $ctrl = read_file("$root/lib/JawnOS/Controller/manager_intelligence.pm");
my $board = read_file("$root/templates/apps/intelligence/claim_board.html.ep");
my $js = read_file("$root/public/js/manager/ide_agent.js");
my $help = read_file("$root/perl/help/topics_apps.pl");

like($routes, qr/\[92029, 'post', '\/manager\/intelligence\/claims\/team\/create', 'action_92029'\]/, 'the create-team route is registered');
like($ctrl, qr/sub action_92029\b/, 'the create-team action exists');
like($ctrl, qr/&subs::agent_team_create\(\$common, %a\)/, 'the action calls the domain create');
like($ctrl, qr/agent_claims => 'changed'/, 'creating a team nudges open boards');
unlike($ctrl, qr/add team wants a leader/, 'the create action no longer requires a leader');
like($board, qr/class="claim_team_add" data-claim-action="team-create"/, 'the Teams panel has the Add team form');
unlike($board, qr/name="leader"[^\n]*required/, 'the form does not require a leader');
like($board, qr/name="root_job"/, 'the form offers a root job');
like($board, qr/name="task"/, 'the form offers a task');
like($js, qr/\/manager\/intelligence\/claims\/team\/create/, 'the JS posts to the create-team route');
like($js, qr/claim_team_controls form/, 'the form submit is delegated');
unlike($js, qr/Add team wants a leader/, 'the form submit no longer refuses without a leader');
like($help, qr/Add team creates a team with an optional leader/, 'the IDE help topic describes Add team');

# The 3s board poll re-renders #ide_claims. A focused-only draft restore loses
# the other filled Add team fields (leader/team/root_job/task) when focus moves
# between them, so the required leader is blank on submit, native validation
# blocks it, and no team/create POST is sent. The board must snapshot and
# restore EVERY draft control across the swap, not only document.activeElement.
like($js, qr/function ideTeamFormDraftsCapture\b/, 'the board snapshots all draft form controls before a poll swap');
like($js, qr/target\.find\('input, textarea, select'\)/, 'draft capture covers every input, textarea and select, not only the focused field');
like($js, qr/ideTeamFormDraftsCapture\(target,\s*document\.activeElement\).*?target\.html\(response\.html\)/s, 'all drafts are captured before the pane HTML is replaced');
like($js, qr/target\.html\(response\.html\).*?ideTeamFormDraftsRestore\(target,\s*formDrafts\)/s, 'the captured values, focus and caret are restored after the swap');
like($js, qr/claim_team_prompt_form textarea\[name="prompt"\]/, 'generic draft preservation leaves team prompt textareas to their own draft path');

done_testing();

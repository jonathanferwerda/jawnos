# tests-for: lib/JawnOS/Domain/Peasantry.pm lib/JawnOS/Domain/AgentTeams.pm lib/JawnOS/Controller/manager_intelligence.pm lib/JawnOS/Routes/manager_intelligence.pm templates/apps/intelligence/claim_board.html.ep public/js/manager/ide_agent.js public/images/peasantry/board.svg docs/agent-teams.md perl/help/topics_apps.pl
# covers:    Peasantry S11 (board job 00000310, epic 00000276): end-to-end over
#            a temp board - add a team and worker, drag/conscript into the team,
#            assign/ack/result, return to the peasantry, remove the idle worker
#            and delete the empty team; the drawing asset and help/docs pins.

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
require JawnOS::Domain::GuideCharacters;
require JawnOS::Domain::AgentTeams;
require JawnOS::Domain::Peasantry;

my $common = tempdir(CLEANUP => 1);
make_path("$common/agent-claims");

local *subs::agent_peasant_resolve_model = sub {
	my ($char, %a) = @_;
	return {
		model => 'local:deep', requested => 'local:deep', source => 'profile',
		reason => 'high reasoning model', character => $char,
		profile => { reasoning => 5, speed => 2, tools => 4, context => 4, vision => 2, cost => 2 },
	};
};

# ---- add team and worker (the S7/S8 board actions' domain half) -------------
my ($team, $terr) = subs::agent_team_create($common, id => '00007720', leader => 'lead-e2e', root_job => '00000310', task => 'peasantry-s11');
ok(ref $team eq 'HASH' && !$terr, 'add team') or diag($terr // '');
my $tid = $team->{'id'};

my ($worker, $werr) = subs::agent_peasant_register($common, agent => 'worker-e2e', character => 'squirrelly', thread => 'th-e2e', host => 'box', ttl => 120);
ok(ref $worker eq 'HASH' && !$werr, 'add worker') or diag($werr // '');
is($worker->{'status'}, 'idle', 'worker parked idle in the commons');
is($worker->{'model'}, 'local:deep', 'worker carries the resolved model');

# ---- drag / conscript (S5) -> join piggyback ---------------------------------
my ($taken, $move_err) = subs::agent_peasant_take($common, 'worker-e2e', $tid, from => 'board', leader => 'lead-e2e');
ok(ref $taken eq 'HASH' && !$move_err, 'drag/conscript the worker into the team') or diag($move_err // '');
is($taken->{'peasant'}{'status'}, 'busy', 'conscripted worker is busy');
ok($taken->{'team'}{'members'}{'worker-e2e'}, 'worker joined the team roster');
ok($taken->{'notified'}, 'the leader got the join piggyback');
is($taken->{'notified'}{'priority'}, 'high', 'the join note is high priority');

# ---- assign / ack / result ---------------------------------------------------
my ($assign, $serr) = subs::agent_team_send($common, $tid, 'lead-e2e', "team:$tid/worker-e2e", 'do the slice', type => 'assign', correlation_id => 'c-e2e');
ok(ref $assign eq 'HASH' && !$serr, 'assign sent') or diag($serr // '');
my ($ack, $aerr) = subs::agent_team_send($common, $tid, 'worker-e2e', 'leader', 'ack c-e2e', type => 'ack', correlation_id => 'c-e2e');
ok(ref $ack eq 'HASH' && !$aerr, 'ack sent');
my ($result, $rerr) = subs::agent_team_send($common, $tid, 'worker-e2e', 'leader', 'done', type => 'result', correlation_id => 'c-e2e');
ok(ref $result eq 'HASH' && !$rerr, 'result sent');
my ($roster_after) = subs::agent_team_load($common, $tid);
is($roster_after->{'assignments'}{'c-e2e'}{'state'}, 'replied', 'assignment reached replied');

# ---- return to the peasantry, remove the idle worker -------------------------
my ($ret, $ret_err) = subs::agent_peasant_return($common, 'worker-e2e', team => $tid);
ok(ref $ret eq 'HASH' && !$ret_err, 'worker returned to the peasantry') or diag($ret_err // '');
is($ret->{'peasant'}{'status'}, 'idle', 'returned worker is idle');
my ($rm, $rm_err) = subs::agent_peasant_remove($common, 'worker-e2e');
ok(ref $rm eq 'HASH' && !$rm_err, 'idle worker removed from the commons') or diag($rm_err // '');
is(scalar @{ (subs::agent_peasant_list($common))[0] }, 0, 'the pool is empty after removing the worker');

# ---- empty the team and delete it -------------------------------------------
my ($del_bad, $del_err) = subs::agent_team_delete($common, $tid);
ok(!$del_bad && $del_err, 'a team with its leader is not deleted');
subs::agent_team_remove_member($common, $tid, 'lead-e2e');
my ($del_ok, $del_ok_err) = subs::agent_team_delete($common, $tid);
ok(ref $del_ok eq 'HASH' && !$del_ok_err, 'the empty team is deleted') or diag($del_ok_err // '');
is(scalar @{ subs::agent_team_list($common) }, 0, 'no teams remain');

# ---- drawing, controls and docs are present ---------------------------------
ok(-f "$root/public/images/peasantry/board.svg", 'the board drawing is shipped');
my $js = read_file("$root/public/js/manager/ide_agent.js");
my $board = read_file("$root/templates/apps/intelligence/claim_board.html.ep");
my $help = read_file("$root/perl/help/topics_apps.pl");
my $docs = read_file("$root/docs/agent-teams.md");
like($board, qr/data-claim-action="team-create"/, 'the board has the add-team form');
like($board, qr/data-claim-action="peasant-register"/, 'the board has the add-worker form');
like($board, qr/claim_team_make_leader/, 'the board has the make-leader control');
like($js, qr/\/manager\/intelligence\/claims\/team\/create/, 'the JS wires add-team');
like($js, qr/\/manager\/intelligence\/claims\/peasant\/register/, 'the JS wires add-worker');
like($js, qr/\/manager\/intelligence\/claims\/peasant\/remove/, 'the JS wires remove-worker');
like($js, qr/\/manager\/intelligence\/claims\/team\/delete/, 'the JS wires delete-team');
like($help, qr/illustrated village-green asset/, 'the help topic describes the drawing');
like($docs, qr/Peasantry S7-S11/, 'docs/agent-teams.md records the S7-S11 board work');

done_testing();

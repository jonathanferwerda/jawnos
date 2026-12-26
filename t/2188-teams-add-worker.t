# tests-for: lib/JawnOS/Controller/manager_intelligence.pm lib/JawnOS/Routes/manager_intelligence.pm lib/JawnOS/Domain/Peasantry.pm templates/apps/intelligence/claim_board.html.ep public/js/manager/ide_agent.js perl/help/topics_apps.pl
# covers:    Peasantry S8 (board job 00000307, epic 00000276): Add worker from
#            the merged Teams pill - parking a worker with a character binding,
#            the POST /claims/peasant/register route (action 92030), the Agent id
#            and character form with the cast datalist, and refusal handling.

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
require JawnOS::Domain::Peasantry;

my $common = tempdir(CLEANUP => 1);
make_path("$common/agent-claims");

local *subs::agent_peasant_resolve_model = sub {
	my ($char, %a) = @_;
	return {
		model => 'local:fast', requested => 'local:fast', source => 'profile',
		reason => 'scored from the work profile', character => $char,
		profile => { reasoning => 3, speed => 4, tools => 3, context => 3, vision => 2, cost => 2 },
	};
};

my ($rec, $err) = subs::agent_peasant_register($common,
	agent => 'worker-add', character => 'squirrelly', thread => 'th-add', host => 'box', ttl => 120, note => 'ready');
ok(ref $rec eq 'HASH' && !$err, 'a worker is parked from the board fields') or diag($err // '');
is($rec->{'status'}, 'idle', 'the new worker is idle in the commons');
is($rec->{'character'}, 'squirrelly', 'the character is stored');
is($rec->{'model'}, 'local:fast', 'the resolved model is stored');
is($rec->{'model_reason'}, 'scored from the work profile', 'the model reason is stored');
is($rec->{'note'}, 'ready', 'the note is stored');

my ($bad, $bad_err) = subs::agent_peasant_register($common, agent => '');
ok(!$bad && $bad_err, 'a worker with no agent id is refused');
like($bad_err // '', qr/agent required/, 'the refusal names the missing agent');

# A worker already on a team cannot be parked again until returned.
my ($team) = subs::agent_team_create($common, leader => 'lead-8');
subs::agent_peasant_take($common, 'worker-add', $team->{'id'}, leader => 'lead-8', notify => 0);
my ($dup, $dup_err) = subs::agent_peasant_register($common, agent => 'worker-add');
ok(!$dup && $dup_err, 'a worker on a team is not parked again');
like($dup_err // '', qr/already/, 'the duplicate refusal says it is already on a team');

my $routes = read_file("$root/lib/JawnOS/Routes/manager_intelligence.pm");
my $ctrl = read_file("$root/lib/JawnOS/Controller/manager_intelligence.pm");
my $board = read_file("$root/templates/apps/intelligence/claim_board.html.ep");
my $js = read_file("$root/public/js/manager/ide_agent.js");
my $help = read_file("$root/perl/help/topics_apps.pl");

like($routes, qr/\[92030, 'post', '\/manager\/intelligence\/claims\/peasant\/register', 'action_92030'\]/, 'the register-worker route is registered');
like($ctrl, qr/sub action_92030\b/, 'the register-worker action exists');
like($ctrl, qr/&subs::agent_peasant_register\(\$common, %a\)/, 'the action calls the peasantry register');
like($board, qr/class="claim_peasant_add" data-claim-action="peasant-register"/, 'the comrades panel has the Add worker form');
like($board, qr/name="agent"[^\n]*required/, 'the worker form requires an agent');
like($board, qr/list="claim_character_list"/, 'the character field opens the cast datalist');
like($board, qr/<datalist id="claim_character_list">/, 'the cast datalist is rendered');
like($js, qr/\/manager\/intelligence\/claims\/peasant\/register/, 'the JS posts to the register-worker route');
like($help, qr/Add worker parks an agent in the commons/, 'the IDE help topic describes Add worker');

done_testing();

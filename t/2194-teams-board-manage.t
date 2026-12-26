# tests-for: lib/JawnOS/Controller/manager_intelligence.pm lib/JawnOS/Routes/manager_intelligence.pm lib/JawnOS/Domain/AgentTeams.pm lib/JawnOS/Domain/Peasantry.pm templates/apps/intelligence/claim_board.html.ep public/js/manager/ide_agent.js perl/help/topics_apps.pl
# covers:    Peasantry S10 (board job 00000309, epic 00000276): managing the
#            Teams board - remove an idle worker, delete an empty team (refuse a
#            team with members), make a member leader; the 92031/92032 routes,
#            the board buttons and the JS POSTs.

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

# ---- remove an idle worker; a busy worker is refused -------------------------
my ($p, $perr) = subs::agent_peasant_register($common, agent => 'p-idle', ttl => 60);
ok(ref $p eq 'HASH' && !$perr, 'idle worker parked');
my ($rm, $rerr) = subs::agent_peasant_remove($common, 'p-idle');
ok(ref $rm eq 'HASH' && !$rerr, 'an idle worker is removed') or diag($rerr // '');
ok(!subs::agent_peasant_load($common, 'p-idle'), 'the removed worker is gone from the pool');

subs::agent_peasant_register($common, agent => 'p-busy', ttl => 60);
my ($team, $terr) = subs::agent_team_create($common, id => '00007710', leader => 'lead-10');
subs::agent_peasant_take($common, 'p-busy', $team->{'id'}, leader => 'lead-10', notify => 0);
my ($brm, $brerr) = subs::agent_peasant_remove($common, 'p-busy');
ok(!$brm && $brerr, 'a busy worker is not removed');
like($brerr // '', qr/busy/, 'the refusal says the worker is busy');

# ---- delete an empty team; a team with members is refused --------------------
my ($del, $derr) = subs::agent_team_delete($common, '00007710');
ok(!$del && $derr, 'a team with members is not deleted');
like($derr // '', qr/has members/, 'the refusal says the team has members');
my ($empty) = subs::agent_team_create($common, id => '00007711', leader => 'lead-11');
subs::agent_team_remove_member($common, '00007711', 'lead-11');
my ($del2, $derr2) = subs::agent_team_delete($common, '00007711');
ok(ref $del2 eq 'HASH' && !$derr2, 'an empty team is deleted') or diag($derr2 // '');
ok(!-f "$common/agent-claims/teams/00007711.json", 'the deleted team roster file is gone');
my ($del3, $derr3) = subs::agent_team_delete($common, '00007711');
ok(!$del3 && $derr3, 'deleting a missing team is refused');

my $routes = read_file("$root/lib/JawnOS/Routes/manager_intelligence.pm");
my $ctrl = read_file("$root/lib/JawnOS/Controller/manager_intelligence.pm");
my $board = read_file("$root/templates/apps/intelligence/claim_board.html.ep");
my $js = read_file("$root/public/js/manager/ide_agent.js");
my $help = read_file("$root/perl/help/topics_apps.pl");

like($routes, qr/\[92033, 'post', '\/manager\/intelligence\/claims\/peasant\/remove', 'action_92033'\]/, 'the remove-worker route is registered');
like($routes, qr/\[92032, 'post', '\/manager\/intelligence\/claims\/team\/delete', 'action_92032'\]/, 'the delete-team route is registered');
like($ctrl, qr/sub action_92033\b/, 'the remove-worker action exists');
like($ctrl, qr/sub action_92032\b/, 'the delete-team action exists');
like($ctrl, qr/&subs::agent_team_delete\(\$common, \$team\)/, 'the delete action calls the domain delete');
like($board, qr/class="claim_peasant_remove"/, 'an idle token has a remove button');
like($board, qr/class="claim_team_delete"/, 'an empty team has a delete button');
like($board, qr/class="claim_team_make_leader"/, 'a member row has a make-leader button');
like($js, qr{/manager/intelligence/claims/peasant/remove}, 'the JS posts the remove-worker route');
like($js, qr{/manager/intelligence/claims/team/delete}, 'the JS posts the delete-team route');
like($js, qr{/manager/intelligence/claims/team/leader}, 'the JS posts the existing leader route');
like($help, qr/an idle worker has a remove button/i, 'the help topic describes the remove button');
like($help, qr/make-leader button/i, 'the help topic describes the make-leader button');

done_testing();

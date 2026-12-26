# tests-for: templates/apps/intelligence/claim_board.html.ep public/js/manager/ide_agent.js templates/ide.html.ep lib/JawnOS/Domain/Intelligence.pm perl/help/topics_apps.pl
# covers:    Peasantry S4 (board job 00000280, epic 00000276): the Teams pill
#            absorbs the peasantry, so there is no separate Peasants pill - the
#            panel centres the idle-worker commons and puts the teams around its
#            perimeter, with the pool payload wired from agent-claims/peasants.
#            Rendering and payload shaping are pinned in t/1194 and t/464.

use strict;
use warnings;
use utf8;

use FindBin;
use lib "$FindBin::Bin/../lib";
use File::Slurp qw(read_file);
use Test::More;

my $root = "$FindBin::Bin/..";
my $board = read_file("$root/templates/apps/intelligence/claim_board.html.ep");
my $ide = read_file("$root/templates/ide.html.ep");
my $intel = read_file("$root/lib/JawnOS/Domain/Intelligence.pm");
my $js = read_file("$root/public/js/manager/ide_agent.js");
my $help = read_file("$root/perl/help/topics_apps.pl");

like($board, qr/data-claim-pill="teams"/, 'the existing Teams pill remains');
unlike($board, qr/data-claim-pill="peasants"/, 'no separate Peasants pill is added');
like($board, qr/data-claim-panel="teams"/, 'the Teams panel is the merged panel');
like($board, qr/claim_peasantry_board/, 'the merged panel has the peasantry-and-teams board layout');
like($board, qr/claim_peasantry_commons/, 'the peasantry commons is the centre of the board');
like($board, qr/claim_peasantry_pool/, 'the commons lists the idle-worker pool');
like($board, qr/claim_peasant_token/, 'each parked worker is drawn as a token');
like($board, qr/claim_model_chip/, 'a token carries the model chip');
like($board, qr/claim_peasantry_team_slot/, 'teams are placed around the perimeter');
like($board, qr/claim_team_members/, 'the team roster stays in the merged panel');
like($board, qr/claim_team_assign/, 'the assignments stay in the merged panel');
like($board, qr/claim_team_message/, 'the team mailbox stays in the merged panel');
like($board, qr/No peasants parked right now\./, 'an empty pool has its own message');
like($board, qr/Peasantry/, 'the commons names the peasantry');

# Team, member, lease and mailbox timestamps are stored as epoch seconds; the
# board must not divide them by 1000 (that showed a fresh team as days old).
like($board, qr/my \$age = time\(\) - int\(\$t->\{'updated_at'\} \|\| 0\);/, 'team age is computed from the stored seconds');
unlike($board, qr/\$t->\{'updated_at'\} \|\| 0\) \/ 1000/, 'team age is not treated as milliseconds');
unlike($board, qr/\$m->\{'last_seen'\} \|\| 0\) \/ 1000/, 'member last seen is not treated as milliseconds');
unlike($board, qr/\$a->\{'lease_until'\} \|\| 0\) \/ 1000/, 'assignment lease is not treated as milliseconds');
unlike($board, qr/\$p->\{'lease_until'\} \|\| 0\) \/ 1000/, 'peasant lease is not treated as milliseconds');
unlike($board, qr/\$p->\{'last_seen'\} \|\| 0\) \/ 1000/, 'peasant last seen is not treated as milliseconds');
unlike($board, qr/\$m->\{'created_at'\} \|\| 0\) \/ 1000/, 'mailbox age is not treated as milliseconds');

like($js, qr/ideClaimsPanelNames = \{ claims: 1, roadmap: 1, graph: 1, audit: 1, teams: 1 \}/,
	'the panel names keep Teams and add no Peasants pill');
like($js, qr/peasantry-and-teams view; there is no separate Peasants pill/,
	'the JS comment records the merge');

like($ide, qr/claim_peasantry_board/, 'the IDE styles the merged board');
like($ide, qr/claim_peasantry_commons/, 'the IDE styles the centre commons');
like($ide, qr/claim_peasant_token/, 'the IDE styles the peasant tokens');
like($ide, qr/claim_peasantry_team_slot_l/, 'the IDE styles perimeter team slots');

like($intel, qr/agent-claims|peasants/, 'the board reads the peasantry store');
like($intel, qr/sub _peasants_run\b|\$_peasants_run/, 'the board has a peasantry reader');
like($intel, qr/\$raw->\{'peasants'\} = \$_peasants_run->\(\$dir\)/, 'the board loads the pool from agent-claims/peasants');
like($intel, qr/\$_peasants_token->\(\$dir\)/, 'the pool digest is in the cache token');
like($intel, qr/peasants => \\\@peasants/, 'the shaped board carries the peasants');
like($intel, qr/peasants => scalar \@peasants/, 'the counts carry the peasant total');

like($help, qr/Teams shows the peasantry commons and the agent teams together in one pill/,
	'the help topic describes the merged Teams pill');

done_testing();

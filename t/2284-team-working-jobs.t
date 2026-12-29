#!/usr/bin/perl
# tests-for: lib/JawnOS/Domain/Intelligence.pm templates/apps/intelligence/claim_board.html.ep templates/ide.html.ep perl/help/topics_apps.pl docs/agent-teams.md
# covers:    Teams modal working jobs: the Jobs column lists the jobs a team is
#            working on even without a manual assignment (a member's live claim
#            carries the job id), with status, elapsed time, the ETA time budget
#            and which agents are on it.

use strict;
use warnings;
use utf8;

use File::Slurp qw(read_file);
use FindBin;
use Test::More;

my $root = "$FindBin::Bin/..";
chdir $root or die "cannot chdir to $root: $!";
require "$root/lib/JawnOS/Domain/Loader.pm";
require "$root/lib/JawnOS/Domain/Intelligence.pm";

my $board_tpl = read_file("$root/templates/apps/intelligence/claim_board.html.ep");
my $ide = read_file("$root/templates/ide.html.ep");
my $intel = read_file("$root/lib/JawnOS/Domain/Intelligence.pm");
my $help = read_file("$root/perl/help/topics_apps.pl");
my $docs = read_file("$root/docs/agent-teams.md");

# ---- the shaped board carries the links the team Jobs view needs -------------
my $raw = {
	ok => 1,
	claims => [
		{ id => '00000001', agent => 'agent-a', name => 'Alice', job_id => '00000700',
		  task => 'slice work', started => 1000, updated => 1000, pulse => 1000, lease_ttl => 3600 },
	],
	jobs => [
		{ id => '00000700', title => 'working job', status => 'claimed', claimed_by => 'agent-a',
		  claimed_at => 1000, updated_at => 1000, estimate_s => 3600, eta_remaining_s => 1200,
		  labels => ['slice'], parent_id => '00000698' },
	],
	teams => [
		{ id => 'db', leader => 'lead', root_job => '00000698',
		  members => { 'agent-a' => { agent => 'agent-a', name => 'Alice' } },
		  queue => [], messages => [],
		  assignments => { c1 => { state => 'queued', job => '00000700', worker => 'agent-a' } } },
	],
};
my $shaped = subs::intelligence_claim_board(raw => $raw, now => 1100, ttl => 3600);
ok(ref $shaped eq 'HASH' && $shaped->{ok}, 'the board shaped') or diag($shaped->{error} // '');
is($shaped->{active}[0]{job_id}, '00000700', 'the shaped claim carries its job_id');
is($shaped->{jobs}[0]{claimed_at}, 1000, 'the shaped job carries claimed_at');
is($shaped->{jobs}[0]{eta_remaining_s}, 1200, 'the shaped job carries its ETA remaining');
is($shaped->{teams}[0]{assignments}[0]{job}, '00000700', 'the shaped assignment carries its job');

# ---- the team Jobs column shows working jobs and their facts ------------------
like($board_tpl, qr/%claims_by_job/, 'the board indexes live claims by job id');
like($board_tpl, qr/\$team_job_ids\{\$jid\} = 1 if length\(\$c->\{'agent'\} \/\/ ''\) && \$member_ids/, 'a live claim by a team member puts its job on the team');
like($board_tpl, qr/\$team_job_ids\{\$j\} = 1 if length \$j;/, 'queue and assignment jobs join the team list');
like($board_tpl, qr/\$team_job_ids\{\$root_job\} = 1 if \@members && length \$root_job/, 'the team root job is included');
like($board_tpl, qr/claim_team_working_row/, 'each working job is drawn as a row');
like($board_tpl, qr/claim_team_subhead.*Working on/s, 'the Jobs column has a Working on heading');
like($board_tpl, qr/&subs::ui\('elapsed'\)/, 'a working job shows its elapsed time');
like($board_tpl, qr/eta_remaining_s.*eta_suggested_s.*estimate_s/s, 'a working job shows its ETA budget');
like($board_tpl, qr/claim_&subs::claim_eta_text\(\$weta\)|claim_eta_text\(\$weta\)/, 'the ETA budget is formatted by claim_eta_text');
like($board_tpl, qr/claim_team_working_agents/, 'a working job names the agents on it');
like($board_tpl, qr/No jobs assigned to this team\./, 'the empty message still exists');
like($ide, qr/\.claim_team_working_row/, 'the IDE styles working job rows');

# ---- source shaping pins ------------------------------------------------------
like($intel, qr/job_id => \$_claim_text->\(\$c->\{'job_id'\}\)/, 'the claim shape adds job_id');
like($intel, qr/claimed_at => int\(\$j->\{'claimed_at'\}/, 'the job shape adds claimed_at');
like($intel, qr/job => \$_claim_text->\(\$a->\{'job'\}\)/, 'the assignment shape adds job');

# ---- help and docs stay current ----------------------------------------------
like($help, qr/lists every job the team is working on/, 'the help topic describes the working job list');
like($help, qr/even without a manual assignment/, 'the help topic says manual assignment is not required');
like($help, qr/elapsed time since it was claimed/, 'the help topic names elapsed time');
like($help, qr/ETA budget/, 'the help topic names the ETA budget');
like($docs, qr/Teams modal working jobs/, 'the teams doc records the change');

done_testing();

#!/usr/bin/perl
# tests-for: .agents/skills/team-manager/SKILL.md AGENTS.md docs/agent-teams.md
# covers:    The team-manager skill turns the owner's Manager brief ("You are the
#            Manager for all of the running agents ... put them in teams ... keep all
#            the agents in loops ... your own team called overlords ... one agent as
#            your assistant") into the Manager procedure: the overlords team and
#            assistant, themed work teams, placing and briefing agents, keeping
#            loops/claims/jobs honest, the speed/security/charm second opinion, and
#            the close-down landing and tidy.

use strict;
use warnings;

use Cwd qw(abs_path);
use FindBin;
use Test::More;
use File::Slurp qw(read_file);

my $root    = abs_path("$FindBin::Bin/..");
my $path    = "$root/.agents/skills/team-manager/SKILL.md";
my $skill   = read_file($path);
my $map     = read_file("$root/AGENTS.md");
my $teams   = read_file("$root/docs/agent-teams.md");

ok(-f $path, 'the team-manager skill exists');

my ($front) = $skill =~ /\A---\n(.*?)\n---\n/s;
ok(defined $front, 'the skill has a frontmatter block');
like($front // '', qr/^name:\s*team-manager\s*$/m,
    'the skill name matches its folder');
like($front // '', qr/^description:.*Manager/im,
    'the description names the Manager seat');
like($front // '', qr/Manager for all of the running agents/,
    'the description matches the short owner brief that should trigger it');

like($map, qr/`team-manager`.*Manager/s,
    'the AGENTS.md map lists the team-manager skill');
like($teams, qr/Team manager skill/,
    'docs/agent-teams.md records the team-manager skill');

like($skill, qr/jawnos_privacy_scope.*name:/s,
    'it names the thread first with jawnos_privacy_scope');
like($skill, qr/overlords/,
    'it creates its own overlords team');
like($skill, qr/assistant/,
    'it keeps one agent as the assistant');
like($skill, qr/one leader may lead many teams|leader may lead many teams/i,
    'it states one leader may lead many teams');
like($skill, qr/themed name|naming theme/,
    'it gives the owner per-team naming themes');

like($skill, qr/jawnos_team action:"add"/,
    'it adds an agent to a team');
like($skill, qr/type:"assign".*job:/s,
    'it assigns work with an assign type and a job id');
like($skill, qr/land_enqueue\.pl --trunk working --wait/,
    'it lands only through the working queue');
like($skill, qr/never\s+`?scripts\/agent_land\.pl`?/s,
    'it forbids direct agent_land.pl without owner permission');
like($skill, qr/loiter/,
    'it keeps agents in loops (loiter for the next job)');
like($skill, qr/complete the job.*release the claim.*remove the worktree/s,
    'it announces the landing board duty');

like($skill, qr/jawnos_claims action:"check"/,
    'it checks claim overlaps before assigning');
like($skill, qr/action:"grant"/,
    'it can extend a member survey budget');
like($skill, qr/trunk blocker/,
    'it handles a trunk blocker through the queue');
like($skill, qr/REVIEW LEDGER|REVIEW LEDGER/i,
    'it requires the assistant review ledger');
like($skill, qr/SPEED and SECURITY/,
    'it reviews for speed and security');
like($skill, qr/ferwerda charm/,
    'it applies the ferwerda charm bar');
like($skill, qr/similar/,
    'it searches the board for duplicates before posting');

like($skill, qr/[Ll]and every\s+worker branch|every\s+worker branch is landed/s,
    'it lands every worker branch at close-down');
like($skill, qr/tidy/,
    'it runs the house tidy at the end');
like($skill, qr/overlords` team last|`overlords` team last/,
    'it closes its own team last');

done_testing();

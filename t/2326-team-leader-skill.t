#!/usr/bin/perl
# tests-for: .agents/skills/team-leader/SKILL.md AGENTS.md docs/agent-teams.md
# covers:    The team-leader skill turns a short brief ("Your name is Picard,
#            you are team leader for the jawnql team") into the full leader
#            procedure: name and seat, leader cycle, team job board, delegating
#            slices, the lead digest, member grants, the leader's own slice,
#            board upkeep, landing and the close-down order.

use strict;
use warnings;

use Cwd qw(abs_path);
use FindBin;
use Test::More;
use File::Slurp qw(read_file);

my $root  = abs_path("$FindBin::Bin/..");
my $path  = "$root/.agents/skills/team-leader/SKILL.md";
my $skill = read_file($path);
my $map   = read_file("$root/AGENTS.md");
my $teams = read_file("$root/docs/agent-teams.md");

ok(-f $path, 'the team-leader skill exists');

my ($front) = $skill =~ /\A---\n(.*?)\n---\n/s;
ok(defined $front, 'the skill has a frontmatter block');
like($front // '', qr/^name:\s*team-leader\s*$/m,
    'the skill name matches its folder');
like($front // '', qr/^description:.*team leader/im,
    'the description names a team leader');
like($front // '', qr/Your name is Picard, you are team leader for the jawnql team/,
    'the description matches the short owner brief that should trigger it');

like($skill, qr/jawnos_privacy_scope.*name:/s,
    'it names the thread first with jawnos_privacy_scope');
like($skill, qr/if_missing/,
    'it creates or reuses the team with if_missing');
like($skill, qr/root_job/,
    'it sets the team root_job so the cycle finds its slices');
like($skill, qr/action:"leader"/,
    'it takes the leader seat explicitly');
like($skill, qr/stay available|status: leader/,
    'it says the leader survey exemption keeps the leader available');
like($skill, qr/peasantry/,
    'it keeps leaders out of the peasantry');
like($skill, qr/One agent belongs to one team|One agent, one team/,
    'it states one agent belongs to one team');

like($skill, qr/action:"cycle"/,
    'it runs the leader cycle');
like($skill, qr/lead-cycle/,
    'it names the CLI leader cycle');
like($skill, qr/action:"board".*op:"publish"/s,
    'it keeps the team job board populated');
like($skill, qr/op:"advertise"/,
    'it advertises available board jobs');
like($skill, qr/type:"assign".*job:/s,
    'it delegates work with an assign type and a job id');
like($skill, qr/correlation/,
    'it tracks delegated work by correlation id');
like($skill, qr/waiting for a job/,
    'it acts on the lead digest waiting-for-a-job members');
like($skill, qr/action:"grant"/,
    'it can extend a member survey budget');
like($skill, qr/feedback/,
    'it leaves and triages team feedback');

like($skill, qr/Do your own slices too/,
    'it tells the leader to do its own slices');
like($skill, qr/land_enqueue\.pl --trunk working --wait/,
    'it lands through the working queue');
like($skill, qr/never\s+`scripts\/agent_land\.pl`/s,
    'it forbids direct agent_land.pl without owner permission');

like($skill, qr/[Ll]and every worker branch/,
    'it lands every delegated worker branch at close-down');
like($skill, qr/close-team/,
    'it closes the team with close-team');
like($skill, qr/close.*after.*landed and accounted for|Close only after delegated work is landed and accounted for/is,
    'it closes only after delegated work is landed and accounted for');
like($skill, qr/never reopen or hand out a completed job/i,
    'it never hands out a completed job again');
like($skill, qr/skill `tidy`/,
    'it runs the tidy skill after closing the team');
like($skill, qr/jawnos_time/,
    'it uses the house clock');
like($skill, qr/scope.*every call|Pass the thread `scope`/is,
    'it passes the privacy scope on every call');

like($map, qr/`team-leader`/,
    'the AGENTS map lists the team-leader skill');
like($teams, qr/\.agents\/skills\/team-leader\/SKILL\.md/,
    'the team doc points at the team-leader skill');
like($teams, qr/t\/2326-team-leader-skill\.t/,
    'the team doc names the skill test');

done_testing();

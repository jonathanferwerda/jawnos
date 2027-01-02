#!/usr/bin/perl
# tests-for: .agents/skills/team-member/SKILL.md AGENTS.md docs/agent-teams.md
# covers:    The team-member skill turns a short brief ("you are to join the
#            jawnql team") into the worker loop: name and join, queued or board
#            work, claim and worktree, ack/result, landing, loitering, context
#            stop, shutdown and goodbye.

use strict;
use warnings;

use Cwd qw(abs_path);
use FindBin;
use Test::More;
use File::Slurp qw(read_file);

my $root  = abs_path("$FindBin::Bin/..");
my $path  = "$root/.agents/skills/team-member/SKILL.md";
my $skill = read_file($path);
my $map   = read_file("$root/AGENTS.md");
my $teams = read_file("$root/docs/agent-teams.md");

ok(-f $path, 'the team-member skill exists');

my ($front) = $skill =~ /\A---\n(.*?)\n---\n/s;
ok(defined $front, 'the skill has a frontmatter block');
like($front // '', qr/^name:\s*team-member\s*$/m,
    'the skill name matches its folder');
like($front // '', qr/^description:.*join a team/im,
    'the description names joining a team');
like($front // '', qr/you are to join the jawnql team/,
    'the description matches the short owner brief that should trigger it');

like($skill, qr/jawnos_privacy_scope.*name:/s,
    'it names the thread with jawnos_privacy_scope');
like($skill, qr/action:"join" id:"<team>"/,
    'it joins the named team');
like($skill, qr/join picks it up|picked/i,
    'it reads the queued job picked up on join');
like($skill, qr/action:"roster"/,
    'it reads the team roster');
like($skill, qr/action:"board" op:"list"/,
    'it reads the team job board');
like($skill, qr/op:"grab"/,
    'it can grab an advertised board job');
like($skill, qr/worker belongs to one team|leader may lead many teams/i,
    'it states a worker belongs to one team and a leader may lead many');
like($skill, qr/leader seat/,
    'it does not take the leader seat when only told to join');

like($skill, qr/jawnos_loiter for:"job"/,
    'it waits for work with jawnos_loiter');
like($skill, qr/peasant.*op:"await"|op:"await"/,
    'it names the pool await loop');
like($skill, qr/70% context|context is full|context gate/i,
    'it stops at the context gate');
like($skill, qr/action:"ack".*correlation_id/s,
    'it acknowledges the assignment by correlation id');
like($skill, qr/action:"result".*correlation_id/s,
    'it reports the result by correlation id');
like($skill, qr/worktree add/,
    'it creates a worktree for the slice');
like($skill, qr/job:"<job>"/,
    'it links the claim to the assigned job');
like($skill, qr/tests_for\.pl --staged --run/,
    'it runs the staged tests');
like($skill, qr/docs_for_change\.pl --staged/,
    'it keeps the touched docs current');
like($skill, qr/land_enqueue\.pl\s+--trunk working --wait/s,
    'it lands through the working queue');
like($skill, qr/never use\s+`scripts\/agent_land\.pl`/is,
    'it forbids direct agent_land.pl without owner permission');
like($skill, qr/Jawn-Job:/,
    'it completes the job with the landing trailer');
like($skill, qr/peasant_returned/,
    'it knows a completed result may return it to the peasantry');
like($skill, qr/heartbeat/,
    'it names the lease heartbeat');
like($skill, qr/grant/,
    'it asks the leader for a survey grant');
like($skill, qr/shutdown/,
    'it handles the leader shutdown note');
like($skill, qr/jawnos_goodbye/,
    'it calls goodbye as the last action');
like($skill, qr/never take or reopen a completed job/i,
    'it never takes or reopens a completed job');
like($skill, qr/Do not close the team|Do not close/i,
    'it leaves closing the team to the leader');
like($skill, qr/skill `team-leader`|team-leader/,
    'it points at the leader counterpart');
like($skill, qr/jawnos_time/,
    'it uses the house clock');

like($map, qr/`team-member`/,
    'the AGENTS map lists the team-member skill');
like($teams, qr/\.agents\/skills\/team-member\/SKILL\.md/,
    'the team doc points at the team-member skill');
like($teams, qr/t\/2327-team-member-skill\.t/,
    'the team doc names the skill test');

done_testing();

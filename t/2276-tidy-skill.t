#!/usr/bin/perl
# tests-for: .agents/skills/tidy/SKILL.md AGENTS.md
# covers:    The tidy skill names the house-cleaning duties: expiring agents,
#            teams, peasants, claims and names; stopping stray tests/probes
#            on this dev box and every House machine in remote_machine.pl
#            list (hub, goujawn, laptop, table, phone, ...); salvaging and
#            landing real unlanded work; and sweeping worktrees with worktree_gc.

use strict;
use warnings;

use Cwd qw(abs_path);
use FindBin;
use Test::More;
use File::Slurp qw(read_file);

my $root = abs_path("$FindBin::Bin/..");
my $skill = read_file("$root/.agents/skills/tidy/SKILL.md");
my $map = read_file("$root/AGENTS.md");

like($skill, qr/remote_machine\.pl ssh/,
	'the tidy skill checks House peers over SSH by signatorial');
like($skill, qr/remote_machine\.pl list/,
	'it derives every House machine from the roster');
like($skill, qr/hub.*goujawn|goujawn.*hub/s,
	'it names hub and goujawn among the House machines');
like($skill, qr/every other House machine|every House machine/i,
	'it applies to every House machine, not a fixed subset');
like($skill, qr/unreachable|timed out/i,
	'it reports and retries an unreachable peer instead of skipping it');
like($skill, qr/close-team/,
	'it closes abandoned teams');
like($skill, qr/peasant reap/,
	'it reaps expired peasants');
like($skill, qr/name prune --force/,
	'it prunes inactive names');
like($skill, qr/agent_claim\.pl prune/,
	'it prunes stale claims');
like($skill, qr/release --id.*--force/s,
	'it releases every remaining stale claim by id with --force until none remain');
like($skill, qr/no stale claims at all|no stale section/s,
	'it verifies the board has no stale claims left, not just a pruned pass');
like($skill, qr/goodbye runs before an\s+agent returns/is,
	'it requires goodbye (claim release) before an agent returns');
like($skill, qr/agent_peasant_return.*agent_peasant_remove|agent_peasant_return.*release/s,
	'it names the code return paths that release claims before parking an agent');
like($skill, qr/worktree_gc\.pl --trunk working --apply/,
	'it sweeps landed worktrees with worktree_gc');
like($skill, qr/land_enqueue\.pl --trunk working --wait/,
	'it lands real unlanded work through the queue');
like($skill, qr/land all delegated work/i,
	'it requires the leader to land all delegated work before the tidy');
like($skill, qr/close the team only after.*landed and accounted for/is,
	'it orders team close after delegated work is landed and accounted for');
like($skill, qr/keep or restore its claim/i,
	'it keeps or restores a still-working agent claim until the landing verdict');
like($skill, qr/tests_for\.pl --staged --run/,
	'it runs the staged tests before landing');
like($map, qr/`tidy`/,
	'the AGENTS map lists the tidy skill');

done_testing();

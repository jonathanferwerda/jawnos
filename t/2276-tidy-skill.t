#!/usr/bin/perl
# tests-for: .agents/skills/tidy/SKILL.md AGENTS.md
# covers:    The tidy skill names the house-cleaning duties: expiring agents,
#            teams, peasants, claims and names; stopping stray tests/probes
#            locally and on phone/laptop/table; salvaging and landing real
#            unlanded work; and sweeping worktrees with worktree_gc.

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
	'the tidy skill checks the phone, laptop and table over SSH by signatorial');
like($skill, qr/close-team/,
	'it closes abandoned teams');
like($skill, qr/peasant reap/,
	'it reaps expired peasants');
like($skill, qr/name prune --force/,
	'it prunes inactive names');
like($skill, qr/agent_claim\.pl prune/,
	'it prunes stale claims');
like($skill, qr/worktree_gc\.pl --trunk working --apply/,
	'it sweeps landed worktrees with worktree_gc');
like($skill, qr/land_enqueue\.pl --trunk working --wait/,
	'it lands real unlanded work through the queue');
like($skill, qr/tests_for\.pl --staged --run/,
	'it runs the staged tests before landing');
like($map, qr/`tidy`/,
	'the AGENTS map lists the tidy skill');

done_testing();

#!/usr/bin/perl

# tests-for: scripts/test_budget.pl
# covers:    the shared test budget - the cores probe, headroom, capacity,
#            reserve, lander and iterate jobs across box sizes, the override
#            clamps, the CLI, and the runner's dry-run default

use strict;
use warnings;

use FindBin;
use lib "$FindBin::Bin/lib", "t/lib";
use IPC::Open3 qw(open3);
use JSON::PP ();
use Symbol qw(gensym);
use Test::More;

my $budget = "$FindBin::Bin/../scripts/test_budget.pl";
my $runner = "$FindBin::Bin/../scripts/run_tests.pl";

# Every check runs the script in a child with a scrubbed budget environment, so
# the suite that runs this file cannot decide what these numbers are.
sub run_cmd {
	my (@cmd) = @_;
	my $err = gensym;
	my $pid = open3(my $in, my $out, $err, @cmd);
	close $in;
	local $/;
	my $stdout = <$out> // '';
	my $stderr = <$err> // '';
	waitpid($pid, 0);
	return ($? >> 8, $stdout . $stderr);
}

sub budget_json {
	my (%env) = @_;
	local %ENV = %ENV;
	delete @ENV{qw(JAWNOS_TEST_CORES JAWNOS_TEST_HEADROOM JAWNOS_TEST_SLOTS
		JAWNOS_TEST_RESERVE JAWNOS_LAND_JOBS)};
	$ENV{$_} = $env{$_} for keys %env;
	my ($rc, $out) = run_cmd($^X, $budget, '--json');
	my $plan = $rc == 0 ? eval { JSON::PP->new->decode($out) } : undef;
	return ($rc, $plan, $out);
}

sub plan_for {
	my ($cores, %env) = @_;
	my ($rc, $plan, $out) = budget_json(%env, JAWNOS_TEST_CORES => $cores);
	is($rc, 0, "the budget exits cleanly at $cores cores") or do {
		diag($out);
		return undef;
	};
	ok($plan, "the budget prints JSON at $cores cores") or do {
		diag($out);
		return undef;
	};
	return $plan;
}

# headroom, capacity, reserve, lander_jobs, iterate_jobs
my %want = (
	1  => [1,  1, 0,  1,  1],
	2  => [1,  1, 0,  1,  1],
	4  => [1,  3, 1,  2,  2],
	8  => [2,  6, 2,  4,  4],
	12 => [3,  9, 3,  6,  6],
	16 => [4, 12, 4,  8,  8],
	32 => [4, 28, 9, 18, 19],
);
my @fields = qw(headroom capacity reserve lander_jobs iterate_jobs);

for my $cores (sort { $a <=> $b } keys %want) {
	my $plan = plan_for($cores) or next;
	is($plan->{'cores'}, $cores, "cores $cores: the plan reports the box size");
	for my $i (0 .. $#fields) {
		my $field = $fields[$i];
		is($plan->{$field}, $want{$cores}[$i], "cores $cores: $field");
	}
}

# JAWNOS_TEST_SLOTS sets the capacity directly; the shares follow from it.
my $plan = plan_for(8, JAWNOS_TEST_SLOTS => 3);
is($plan->{'capacity'}, 3, 'JAWNOS_TEST_SLOTS sets the capacity');
is($plan->{'reserve'}, 1, 'the reserve follows the overridden capacity');
is($plan->{'lander_jobs'}, 2, 'and so do the lander jobs');
is($plan->{'iterate_jobs'}, 2, 'and the iterate share');

# The reserve may never claim the last slot, or iterate work would starve.
$plan = plan_for(8, JAWNOS_TEST_RESERVE => 99);
is($plan->{'reserve'}, 5, 'JAWNOS_TEST_RESERVE clamps to capacity - 1');
$plan = plan_for(8, JAWNOS_TEST_RESERVE => 1);
is($plan->{'reserve'}, 1, 'a smaller reserve is honoured');

# The lander may use the whole capacity but no more.
$plan = plan_for(8, JAWNOS_LAND_JOBS => 99);
is($plan->{'lander_jobs'}, 6, 'JAWNOS_LAND_JOBS clamps to capacity');
$plan = plan_for(8, JAWNOS_LAND_JOBS => 3);
is($plan->{'lander_jobs'}, 3, 'a smaller lander count is honoured');

# A bad value is ignored rather than made fatal or silently zero.
$plan = plan_for(8, JAWNOS_TEST_SLOTS => 'many', JAWNOS_TEST_RESERVE => 'x',
	JAWNOS_LAND_JOBS => 'nope');
is_deeply([@$plan{qw(capacity reserve lander_jobs)}], [6, 2, 4],
	'bad override values fall back to the default budget');
$plan = plan_for(8, JAWNOS_TEST_SLOTS => 0);
is($plan->{'capacity'}, 6, 'JAWNOS_TEST_SLOTS of zero is ignored');

# The CLI: --cores sizes a plan for another box, and an unknown switch is a
# usage error rather than a silent default.
{
	local %ENV = %ENV;
	delete @ENV{qw(JAWNOS_TEST_CORES JAWNOS_TEST_HEADROOM JAWNOS_TEST_SLOTS
		JAWNOS_TEST_RESERVE JAWNOS_LAND_JOBS)};
	my ($rc, $out) = run_cmd($^X, $budget, '--cores', '16', '--json');
	my $plan = eval { JSON::PP->new->decode($out) };
	is($rc, 0, '--cores exits cleanly');
	is($plan->{'cores'}, 16, '--cores N sizes the plan');
	is($plan->{'capacity'}, 12, 'and the capacity follows');
}
{
	local %ENV = %ENV;
	delete @ENV{qw(JAWNOS_TEST_CORES JAWNOS_TEST_HEADROOM JAWNOS_TEST_SLOTS
		JAWNOS_TEST_RESERVE JAWNOS_LAND_JOBS)};
	$ENV{'JAWNOS_TEST_CORES'} = 8;
	my ($rc, $out) = run_cmd($^X, $budget);
	is($rc, 0, 'a bare run exits cleanly');
	like($out, qr/\bcapacity 6\b/, 'and prints one line naming the capacity');
}
{
	local %ENV = %ENV;
	my ($rc, $out) = run_cmd($^X, $budget, '--bogus');
	isnt($rc, 0, 'an unknown argument exits non-zero');
	like($out, qr/unknown argument/, 'and names the argument');
}

# Integration: the runner's default job count is the budget's capacity. Clear
# the ambient slots override so the environment the suite runs in cannot move it.
sub runner_dry {
	my ($cores) = @_;
	local %ENV = %ENV;
	delete @ENV{qw(JAWNOS_TEST_CORES JAWNOS_TEST_HEADROOM JAWNOS_TEST_SLOTS
		JAWNOS_TEST_RESERVE JAWNOS_LAND_JOBS)};
	$ENV{'JAWNOS_TEST_CORES'} = $cores;
	return run_cmd($^X, $runner, '--dry-run');
}

my ($rc, $out) = runner_dry(16);
is($rc, 0, 'the runner dry-run exits cleanly');
like($out, qr/--jobs 12\b/, 'a 16-core box runs the suite at 12 jobs');

($rc, $out) = runner_dry(4);
like($out, qr/--jobs 3\b/, 'a 4-core box runs the suite at 3 jobs');

done_testing;

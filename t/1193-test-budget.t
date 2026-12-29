#!/usr/bin/perl

# tests-for: scripts/test_budget.pl
# covers:    the shared test budget - the cores probe, headroom, capacity,
#            reserve, lander and iterate jobs across box sizes, the override
#            clamps, the CLI, and the runner's dry-run default

use strict;
use warnings;

use FindBin;
use lib "$FindBin::Bin/lib", "t/lib";
use File::Path qw(make_path);
use File::Spec ();
use File::Temp qw(tempdir);
use IPC::Open3 qw(open3);
use JSON::PP ();
use POSIX ();
use Symbol qw(gensym);
use Test::More;

my $budget = "$FindBin::Bin/../scripts/test_budget.pl";
my $runner = "$FindBin::Bin/../scripts/run_tests.pl";
require "$FindBin::Bin/../scripts/test_budget.pl";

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

# --- the slot directory and the gate lease ----------------------------------

subtest 'slots_dir honours its precedence' => sub {
	local %ENV = %ENV;
	my $uid = $<;
	$ENV{'JAWNOS_TEST_SLOTS_DIR'} = '/explicit/slots';
	$ENV{'HOME'} = '/home/someone';
	$ENV{'XDG_RUNTIME_DIR'} = '/run/user/1';
	is(TestBudget::slots_dir(), '/explicit/slots', 'JAWNOS_TEST_SLOTS_DIR wins outright');

	delete $ENV{'JAWNOS_TEST_SLOTS_DIR'};
	is(TestBudget::slots_dir(), "/home/someone/.president/jawnos-test-slots-$uid",
		'HOME beats XDG_RUNTIME_DIR when both are set');

	delete $ENV{'HOME'};
	is(TestBudget::slots_dir(), "/run/user/1/jawnos-test-slots-$uid",
		'XDG_RUNTIME_DIR is the next fallback');

	delete $ENV{'XDG_RUNTIME_DIR'};
	is(TestBudget::slots_dir(), File::Spec->tmpdir . "/jawnos-test-slots-$uid",
		'the system temp dir is the last fallback');
};

subtest 'the lease round-trips and clears' => sub {
	my $dir = tempdir(CLEANUP => 1);
	local %ENV = %ENV;
	$ENV{'JAWNOS_TEST_SLOTS_DIR'} = $dir;

	ok(TestBudget::gate_write(3), 'the lease is written');
	my $lease = TestBudget::gate_read();
	ok($lease, 'and reads back');
	is($lease->{'pid'}, $$, 'with this process pid');
	is($lease->{'jobs'}, 3, 'and the job count');
	ok(TestBudget::gate_active(), 'a fresh lease from a live pid is active');

	TestBudget::gate_clear();
	is(TestBudget::gate_read(), undef, 'the lease file is gone');
	ok(!TestBudget::gate_active(), 'and it is no longer active');
};

subtest 'a live foreign lease is not overwritten or cleared' => sub {
	my $dir = tempdir(CLEANUP => 1);
	local %ENV = %ENV;
	$ENV{'JAWNOS_TEST_SLOTS_DIR'} = $dir;

	my $pid = fork();
	die "fork: $!" unless defined $pid;
	if (!$pid) { select(undef, undef, undef, 15); POSIX::_exit(0); }
	open(my $fh, '>', "$dir/gate.lease") or die "$dir/gate.lease: $!";
	print $fh "$pid " . int(time()) . " 2\n";
	close $fh;

	ok(TestBudget::gate_active(), 'the foreign lease is live');
	is(TestBudget::gate_write(4), 1, 'gate_write reports a lease is held');
	is(TestBudget::gate_read()->{'pid'}, $pid, 'and does not take over the foreign pid');
	TestBudget::gate_clear();
	ok(-e "$dir/gate.lease", 'gate_clear leaves a live foreign lease in place');

	kill 'TERM', $pid;
	waitpid($pid, 0);
	TestBudget::gate_clear();
	ok(!-e "$dir/gate.lease", 'a stale foreign lease can be cleared');
};

subtest 'a lease past its age is ignored' => sub {
	my $dir = tempdir(CLEANUP => 1);
	local %ENV = %ENV;
	$ENV{'JAWNOS_TEST_SLOTS_DIR'} = $dir;
	$ENV{'JAWNOS_GATE_LEASE_MAX'} = 60;

	open(my $old, '>', "$dir/gate.lease") or die "$dir/gate.lease: $!";
	print $old "$$ " . (int(time()) - 120) . " 2\n";
	close $old;
	is(TestBudget::gate_active(), undef, 'a lease older than the max is ignored');

	open(my $fresh, '>', "$dir/gate.lease") or die "$dir/gate.lease: $!";
	print $fresh "$$ " . int(time()) . " 2\n";
	close $fresh;
	ok(TestBudget::gate_active(), 'a fresh lease under the same max is active');
};

subtest 'a lease whose writer is gone is ignored' => sub {
	my $dir = tempdir(CLEANUP => 1);
	local %ENV = %ENV;
	$ENV{'JAWNOS_TEST_SLOTS_DIR'} = $dir;

	my $pid = fork();
	die "fork: $!" unless defined $pid;
	POSIX::_exit(0) if !$pid;
	waitpid($pid, 0);

	open(my $fh, '>', "$dir/gate.lease") or die "$dir/gate.lease: $!";
	print $fh "$pid " . int(time()) . " 1\n";
	close $fh;
	is(TestBudget::gate_active(), undef, 'a lease from a dead pid is ignored');
};

subtest 'gate_write refuses an unwritable directory' => sub {
	my $base = tempdir(CLEANUP => 1);
	my $dir = "$base/readonly";
	make_path($dir);
	chmod 0555, $dir or die "chmod $dir: $!";
	SKIP: {
		skip 'the owner may write anyway (root or a permissive fs)', 1 if -w $dir;
		local %ENV = %ENV;
		$ENV{'JAWNOS_TEST_SLOTS_DIR'} = $dir;
		ok(!TestBudget::gate_write(2), 'the lease is refused on a read-only directory');
	}
	chmod 0755, $dir or die "chmod $dir: $!";
};

subtest 'gate_claim_all raises the lease to the whole capacity' => sub {
	my $dir = tempdir(CLEANUP => 1);
	local %ENV = %ENV;
	$ENV{'JAWNOS_TEST_SLOTS_DIR'} = $dir;

	is(TestBudget::gate_claim_all(6), 1, 'with no lease the runner writes its own full lease and owns it');
	my $lease = TestBudget::gate_read();
	is($lease->{'pid'}, $$, 'the lease names this runner');
	is($lease->{'jobs'}, 6, 'and claims every slot');
	TestBudget::gate_clear();
	ok(!TestBudget::gate_active(), 'and the runner clears it');

	ok(TestBudget::gate_write(4), 'the lander holds a 4-job lease');
	is(TestBudget::gate_claim_all(6), 1, 'a lease this process wrote is raised to the whole capacity');
	$lease = TestBudget::gate_read();
	is($lease->{'jobs'}, 6, 'the lease now claims every slot');
	is($lease->{'pid'}, $$, 'kept on the writing pid, which is still this process');
	TestBudget::gate_clear();

	my $parent = POSIX::getppid();
	SKIP: {
		skip 'getppid is not usable here', 6 if !$parent || $parent <= 1 || $parent == $$;
		open(my $fh, '>', "$dir/gate.lease") or die "$dir/gate.lease: $!";
		print $fh "$parent " . int(time()) . " 4\n";
		close $fh;
		is(TestBudget::gate_claim_all(6), 0, 'an ancestor\'s 4-job lease is raised without taking ownership');
		$lease = TestBudget::gate_read();
		is($lease->{'jobs'}, 6, 'the ancestor lease now claims every slot');
		is($lease->{'pid'}, $parent, 'and keeps the lander pid that still owns it');
		TestBudget::gate_clear();
		is(TestBudget::gate_read()->{'jobs'}, 6, 'gate_clear leaves a live ancestor lease in place');
		unlink "$dir/gate.lease";
	}

	my $foreign = fork();
	die "fork: $!" unless defined $foreign;
	if (!$foreign) {
		select(undef, undef, undef, 15);
		POSIX::_exit(0);
	}
	# A descendant is not an ancestor: its lease is foreign and left alone.
	open(my $gfh, '>', "$dir/gate.lease") or die "$dir/gate.lease: $!";
	print $gfh "$foreign " . int(time()) . " 2\n";
	close $gfh;
	is(TestBudget::gate_claim_all(6), 0, 'a live foreign lease is left alone');
	is(TestBudget::gate_read()->{'jobs'}, 2, 'and its job count is unchanged');
	is(TestBudget::gate_read()->{'pid'}, $foreign, 'and its owner is unchanged');
	kill 'TERM', $foreign;
	waitpid($foreign, 0);
	TestBudget::gate_clear();
};

done_testing;

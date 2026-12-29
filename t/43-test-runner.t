# tests-for: scripts/run_tests.pl scripts/run_tests_fork.pl
# suite: exclusive
# covers:    the suite runner - the fork engine, its job cap, the shared slot
#            pool, the lander's reserved slots, weighted `# suite: slots`, the
#            per-test timeout that kills a hung file and its duration hint, the
#            prove fallback, the nightly opt-in, and the commit stamp that names
#            the tree a run actually tested

use strict;
use warnings;

use FindBin;
use lib "$FindBin::Bin/lib", "t/lib";
use File::Temp qw(tempdir);
use Fcntl qw(:flock);
use IPC::Open3 qw(open3);
use POSIX ();
use Symbol qw(gensym);
use JSON::PP ();
use Test::More;

# scripts/run_tests.pl boots the harness once and forks one child per test
# (scripts/run_tests_fork.pl); prove remains the fallback for switches the
# engine does not understand. This file pins the command the runner builds,
# the job cap the pre-push hook relies on, and - by actually running the engine
# on two tiny tests - that a failure still fails the run.
#
# The command checks use --dry-run only; they must never launch the suite from
# inside the suite. The engine checks run two synthetic tests outside t/.

my $runner = "$FindBin::Bin/../scripts/run_tests.pl";
my $engine = "$FindBin::Bin/../scripts/run_tests_fork.pl";

# Every engine check below runs a nested suite. Give it a private slot directory
# so the checks never read or write the real per-user pool.
my $TEST_SLOT_DIR = tempdir(CLEANUP => 1);

sub dry {
	my @args = @_;
	my $err = gensym;
	my $pid = open3(my $in, my $out, $err, $^X, $runner, '--dry-run', @args);
	close $in;
	local $/;
	my $stdout = <$out> // '';
	my $stderr = <$err> // '';
	waitpid($pid, 0);
	return ($? >> 8, $stdout . $stderr);
}

sub run_engine {
	my @args = @_;
	local $ENV{'JAWNOS_TEST_SLOTS_DIR'} = $ENV{'JAWNOS_TEST_SLOTS_DIR'} // $TEST_SLOT_DIR;
	my $err = gensym;
	my $pid = open3(my $in, my $out, $err, $^X, $runner, @args);
	close $in;
	local $/;
	my $stdout = <$out> // '';
	my $stderr = <$err> // '';
	waitpid($pid, 0);
	return ($? >> 8, $stdout . $stderr);
}

# Same run, streams kept apart: the moved-HEAD warning has to be on STDERR and
# the summary on STDOUT, or a script reading one gets the other's words.
sub run_engine_split {
	my @args = @_;
	local $ENV{'JAWNOS_TEST_SLOTS_DIR'} = $ENV{'JAWNOS_TEST_SLOTS_DIR'} // $TEST_SLOT_DIR;
	my $err = gensym;
	my $pid = open3(my $in, my $out, $err, $^X, $runner, @args);
	close $in;
	local $/;
	my $stdout = <$out> // '';
	my $stderr = <$err> // '';
	waitpid($pid, 0);
	return ($? >> 8, $stdout, $stderr);
}


# Run the fork engine directly, for its --print-timeout/--print-slots surfaces
# that answer without booting or running a test.
sub engine_cmd {
	my @args = @_;
	my $err = gensym;
	my $pid = open3(my $in, my $out, $err, $^X, $engine, @args);
	close $in;
	local $/;
	my $stdout = <$out> // '';
	my $stderr = <$err> // '';
	waitpid($pid, 0);
	return ($? >> 8, $stdout, $stderr);
}

# A tiny test that records its start and end in POOL_LOG and sleeps 0.15 s, so
# a run's peak concurrency can be read back from the log.
sub write_pool_test {
	my ($path, $header) = @_;
	open(my $fh, '>', $path) or die "$path: $!";
	print $fh $header if defined $header && length $header;
	print $fh <<'PERL';
use Test::More;
open(my $f, '>>', $ENV{POOL_LOG}) or die $!;
print $f "s $$\n";
close $f;
select(undef, undef, undef, 0.15);
open(my $g, '>>', $ENV{POOL_LOG}) or die $!;
print $g "e $$\n";
close $g;
ok(1, 'fine');
done_testing;
PERL
	close $fh;
	return $path;
}

sub max_concurrency {
	my ($log) = @_;
	my @events;
	if (open(my $fh, '<', $log)) {
		@events = map { chomp; $_ } <$fh>;
		close $fh;
	}
	my ($live, $max) = (0, 0);
	for my $event (@events) {
		$live++ if $event =~ /^s /;
		$live-- if $event =~ /^e /;
		$max = $live if $live > $max;
	}
	return $max;
}

# The runner and the lander share scripts/test_budget.pl, so ask the same
# module rather than guessing the formula.
require "$FindBin::Bin/../scripts/test_budget.pl";
my $capacity = TestBudget::capacity();
my $cores = TestBudget::cores();

# 1. bare invocation: the fork engine, parallel at the box's test capacity,
#    defaulting to t/
my ($rc, $out) = dry();
is($rc, 0, 'the runner exits cleanly');
like($out, qr{^\S*perl scripts/run_tests_fork\.pl --jobs (\d+) t\n$},
	'bare run uses the fork engine and defaults to t/');
my ($jobs) = $out =~ /--jobs (\d+)/;
is($jobs, $capacity,
	"the default job count is cores minus the house's headroom (cores=$cores, capacity=$capacity)");

# 2. --serial turns parallel off
($rc, $out) = dry('--serial');
like($out, qr{^\S*perl scripts/run_tests_fork\.pl --serial t\n$},
	'--serial drops the job flag');

# 3. an explicit job count passes through, clamped to the test capacity. Ask
#    for three when the box has them, but a small cgroup may only offer two.
my $want = $capacity >= 3 ? 3 : $capacity;
($rc, $out) = dry("--jobs=$want");
like($out, qr{^\S*perl scripts/run_tests_fork\.pl --jobs $want t\n$},
	"--jobs=$want is honoured");

($rc, $out) = dry('--jobs', $capacity + 40);
my ($asked) = $out =~ /--jobs (\d+)/;
is($asked, $capacity, 'a job count above the test capacity is clamped');

# 4. -v and targets pass through to the engine; t/ is appended only when there
#    is no target
($rc, $out) = dry('-v', 't/01-names.t');
like($out, qr{^\S*perl scripts/run_tests_fork\.pl --jobs \d+ -v t/01-names\.t\n$},
	'targets pass through untouched');
($rc, $out) = dry('-v');
like($out, qr{^\S*perl scripts/run_tests_fork\.pl --jobs \d+ -v t\n$},
	'a switch alone still gets the t/ target');

# 5. --prove builds the old prove command. prove reads no nightly marker, so
#    the fallback expands the directory itself and keeps the landing gate free
#    of `# suite: nightly` tests.
($rc, $out) = dry('--prove');
like($out, qr{^prove -l -j \d+ t/00-load\.t\b},
	'--prove is the old path and names the tests explicitly');
like($out, qr{\bt/01-names\.t\b}, 'the expanded target list reaches the named file');
unlike($out, qr{t/332-engine-build-real-crate\.t},
	'the prove fallback drops nightly tests');

($rc, $out) = dry('--prove', '--timer', 't/01-names.t');
like($out, qr{^prove -l -j \d+ --timer t/01-names\.t\n$},
	'--prove passes prove switches through');

# 6. a prove switch the engine does not know falls back automatically
($rc, $out) = dry('--timer');
like($out, qr{^prove -l -j \d+ --timer t/00-load\.t\b},
	'an unknown switch falls back to prove');
unlike($out, qr{t/332-engine-build-real-crate\.t},
	'and the fallback still drops nightly tests');

# 7. a bad --jobs is refused rather than silently serialised
($rc, $out) = dry('--jobs=0');
isnt($rc, 0, '--jobs=0 is refused');

# 7b. the shared-pool controls reach the fork engine, and a bad --slots is
# refused instead of silently falling back to the default capacity
($rc, $out) = dry('--slots', '3');
like($out, qr/--slots 3/, '--slots reaches the fork engine');
($rc, $out) = dry('--no-pool');
like($out, qr/--no-pool/, '--no-pool reaches the fork engine');
($rc, $out) = dry('--slots=0');
isnt($rc, 0, '--slots=0 is refused');
($rc, $out) = dry('--slots');
isnt($rc, 0, '--slots with no value is refused');
($rc, $out) = dry('--nice', '5');
like($out, qr/--nice 5/, '--nice reaches the fork engine');
($rc, $out) = dry('--nice=abc');
isnt($rc, 0, 'a non-numeric --nice is refused');
($rc, $out) = dry('--test-timeout', '120');
like($out, qr/--test-timeout 120/, '--test-timeout reaches the fork engine');
($rc, $out) = dry('--no-test-timeout');
like($out, qr/--test-timeout 0/, '--no-test-timeout forwards as --test-timeout 0');
($rc, $out) = dry('--test-timeout=abc');
isnt($rc, 0, 'a non-numeric --test-timeout is refused');

# 7c. the role and reserve controls reach the engine, and a bad value is
# refused rather than silently ignored
($rc, $out) = dry('--role', 'land');
like($out, qr/--role land/, '--role reaches the fork engine');
($rc, $out) = dry('--role=iterate');
like($out, qr/--role iterate/, '--role=iterate is honoured');
($rc, $out) = dry('--reserve', '3');
like($out, qr/--reserve 3/, '--reserve reaches the fork engine');
($rc, $out) = dry('--role', 'wat');
isnt($rc, 0, 'an unknown role is refused');
($rc, $out) = dry('--role');
isnt($rc, 0, '--role with no value is refused');
($rc, $out) = dry('--reserve=abc');
isnt($rc, 0, 'a non-numeric --reserve is refused');
{
	local $ENV{JAWNOS_TEST_ROLE} = 'land';
	local $ENV{JAWNOS_TEST_RESERVE} = '2';
	($rc, $out) = dry();
	like($out, qr{--jobs \d+ t\n$},
		'an environment role and reserve are inherited, not spelled on the command line');
	unlike($out, qr/--role|--reserve/, 'and the default command line is unchanged');
}

# 7d. slots headers: a plain test asks for one, `# suite: slots N` for N, the
# request is clamped to the pool, and exclusive means the whole pool
subtest 'slots headers parse and clamp' => sub {
	my $dir = tempdir(CLEANUP => 1);
	my %spec = (
		plain => "use Test::More;\n",
		three => "# suite: slots 3\nuse Test::More;\n",
		big   => "# suite: slots 20\nuse Test::More;\n",
		zero  => "# suite: slots 0\nuse Test::More;\n",
		alone => "# suite: exclusive\nuse Test::More;\n",
	);
	my %path;
	for my $name (sort keys %spec) {
		my $p = "$dir/$name.t";
		open(my $fh, '>', $p) or die "$p: $!";
		print $fh $spec{$name};
		close $fh;
		$path{$name} = $p;
	}

	local $ENV{JAWNOS_TEST_ROLE};
	local $ENV{JAWNOS_TEST_RESERVE};
	local $ENV{JAWNOS_TEST_SLOTS};
	for my $case ([plain => 1], [three => 3], [big => 8], [zero => 1], [alone => 8]) {
		my ($name, $want) = @$case;
		my ($rc, $out) = engine_cmd('--slots', 8, '--role', 'iterate', '--reserve', 0,
			'--print-slots', $path{$name});
		is($rc, 0, "--print-slots answers for $name");
		is($out, "$want\n", "$name asks for $want slot(s)");
	}
};

# 7e. the per-test timeout follows the duration hint: ten times the recorded
# duration, clamped to 120..1800 s, with 600 s for an unknown test and an
# absolute --test-timeout still winning
subtest 'the per-test timeout follows the duration hint' => sub {
	my $dir = tempdir(CLEANUP => 1);
	my $times = "$dir/times";
	open(my $fh, '>', $times) or die "$times: $!";
	print $fh "30.0\tt/hint.t\n0.5\tt/low.t\n500\tt/high.t\n";
	close $fh;

	local $ENV{JAWNOS_TEST_TIMES} = $times;
	local $ENV{JAWNOS_TEST_TIMEOUT};
	for my $case (
		['t/hint.t', 300, 'ten times the hint'],
		['t/low.t', 120, 'a short hint is clamped up to 120'],
		['t/high.t', 1800, 'a long hint is clamped down to 1800'],
		['t/unknown.t', 600, 'an unknown test falls back to 600'],
	) {
		my ($test, $want, $label) = @$case;
		my ($rc, $out) = engine_cmd('--print-timeout', $test);
		is($rc, 0, "--print-timeout answers for $test");
		is($out, "$want\n", $label);
	}
	my ($rc, $out) = engine_cmd('--test-timeout', 42, '--print-timeout', 't/hint.t');
	is($out, "42\n", 'an absolute --test-timeout wins over the hint');
	($rc, $out) = engine_cmd('--no-test-timeout', '--print-timeout', 't/hint.t');
	is($out, "0\n", '--no-test-timeout prints 0');
};

# 7e2. the whole-run cap is ten minutes for a landing (role land) and off for
# iterate; the flag and environment override it.
subtest 'the suite timeout follows the role and can be overridden' => sub {
	local $ENV{JAWNOS_SUITE_TIMEOUT};
	local $ENV{JAWNOS_TEST_ROLE};
	local $ENV{JAWNOS_TEST_RESERVE};
	my ($rc, $out) = engine_cmd('--role', 'land', '--print-suite-timeout');
	is($rc, 0, '--print-suite-timeout answers');
	is($out, "600\n", 'the land role defaults to a 600 s suite cap');
	($rc, $out) = engine_cmd('--role', 'iterate', '--print-suite-timeout');
	is($out, "0\n", 'iterate has no suite cap by default');
	($rc, $out) = engine_cmd('--role', 'land', '--suite-timeout', '42', '--print-suite-timeout');
	is($out, "42\n", '--suite-timeout overrides the role default');
	{
		local $ENV{JAWNOS_SUITE_TIMEOUT} = '9';
		($rc, $out) = engine_cmd('--role', 'land', '--print-suite-timeout');
		is($out, "9\n", 'JAWNOS_SUITE_TIMEOUT overrides the role default');
	}
	($rc, $out) = engine_cmd('--role', 'land', '--no-suite-timeout', '--print-suite-timeout');
	is($out, "0\n", '--no-suite-timeout disables the cap');
};

# 7e3. a hung child, and a wait for slots that never frees, both turn into a
# failed run at the cap instead of a suite that never returns.
subtest 'the suite timeout stops a hung run' => sub {
	my $dir = tempdir(CLEANUP => 1);
	my $hang = "$dir/hang.t";
	open(my $fh, '>', $hang) or die "$hang: $!";
	print $fh "use Test::More; ok(1, 'started'); select(undef, undef, undef, 30); done_testing;\n";
	close $fh;
	local $ENV{JAWNOS_SUITE_TIMEOUT};
	local $ENV{JAWNOS_TEST_ROLE};
	local $ENV{JAWNOS_IN_SUITE} = '';
	local $ENV{JAWNOS_TEST_TIMES};
	my $t0 = time;
	my ($rc, $out) = run_engine('--no-pool', '--jobs', 1, '--suite-timeout', 1, $hang);
	ok($rc != 0, 'the run fails at the suite cap');
	like($out, qr/suite timed out after 1 s/, 'the output names the suite timeout');
	like($out, qr/Result: FAIL \(suite timeout\)/, 'and the summary is a suite timeout');
	cmp_ok(time - $t0, '<', 20, 'it did not wait out the hanging test');
};

subtest 'the suite timeout bounds an exclusive slot wait' => sub {
	my $dir = tempdir(CLEANUP => 1);
	my $excl = "$dir/exclusive.t";
	open(my $fh, '>', $excl) or die "$excl: $!";
	print $fh "# suite: exclusive\nuse Test::More; ok(1, 'ran'); done_testing;\n";
	close $fh;
	my $holder = fork();
	die "fork: $!" unless defined $holder;
	if (!$holder) {
		open(my $slot, '>>', "$dir/slot-0") or POSIX::_exit(1);
		flock($slot, LOCK_EX) or POSIX::_exit(1);
		select(undef, undef, undef, 15);
		POSIX::_exit(0);
	}
	select(undef, undef, undef, 0.3);
	local $ENV{JAWNOS_TEST_SLOTS_DIR} = $dir;
	local $ENV{JAWNOS_TEST_SLOTS} = 2;
	local $ENV{JAWNOS_SUITE_TIMEOUT};
	local $ENV{JAWNOS_TEST_ROLE};
	local $ENV{JAWNOS_IN_SUITE} = '';
	local $ENV{JAWNOS_TEST_TIMES};
	my $t0 = time;
	my ($rc, $out) = run_engine('--slots', 2, '--jobs', 1, '--suite-timeout', 1, $excl);
	kill 'TERM', $holder;
	waitpid($holder, 0);
	ok($rc != 0, 'the run fails while the exclusive test waits for the pool');
	like($out, qr/suite timed out after 1 s/, 'the output names the suite timeout');
	like($out, qr/no test finished/, 'and says no test could start');
	like($out, qr/not run: .*exclusive\.t/, 'and names the unrun test');
	cmp_ok(time - $t0, '<', 20, 'it did not wait for the other holder');
};

# 7f. an iterating run yields the lander's reserved slots; a landing run may
# use them, whether named by flag or by environment
subtest 'the lander keeps its reserved slots' => sub {
	my $dir = tempdir(CLEANUP => 1);
	my $log = "$dir/pool.log";
	my @tests = map { write_pool_test("$dir/w$_.t", undef) } 1 .. 3;

	my $run = sub {
		my (@args) = @_;
		unlink $log;
		local $ENV{POOL_LOG} = $log;
		local $ENV{JAWNOS_IN_SUITE} = '';
		local $ENV{JAWNOS_TEST_SLOTS};
		my ($rc, $out) = run_engine('--slots', 2, '--jobs', 2, @args, @tests);
		is($rc, 0, 'the run passes');
		return max_concurrency($log);
	};

	{
		local $ENV{JAWNOS_TEST_ROLE};
		local $ENV{JAWNOS_TEST_RESERVE};
		is($run->('--role', 'iterate', '--reserve', 1), 1,
			'an iterate run leaves the reserved slot free');
	}
	{
		local $ENV{JAWNOS_TEST_ROLE};
		local $ENV{JAWNOS_TEST_RESERVE};
		is($run->('--role', 'land', '--reserve', 1), 2,
			'a landing run may use both slots');
	}
	{
		local $ENV{JAWNOS_TEST_ROLE} = 'land';
		local $ENV{JAWNOS_TEST_RESERVE} = 1;
		is($run->(), 2, 'the environment names the lander without flags');
	}
};

# 7g. a test asking for several slots holds them all at once, so a two-slot
# test in a four-slot pool lets exactly one sibling run
subtest 'a weighted test holds all the slots it asks for' => sub {
	my $dir = tempdir(CLEANUP => 1);
	my $log = "$dir/pool.log";
	my @tests = map { write_pool_test("$dir/heavy$_.t", "# suite: slots 2\n") } 1 .. 3;

	local $ENV{POOL_LOG} = $log;
	local $ENV{JAWNOS_IN_SUITE} = '';
	local $ENV{JAWNOS_TEST_SLOTS};
	local $ENV{JAWNOS_TEST_ROLE};
	local $ENV{JAWNOS_TEST_RESERVE};
	my ($rc, $out) = run_engine('--slots', 4, '--jobs', 4, '--reserve', 0, @tests);
	is($rc, 0, 'the run passes');
	is(max_concurrency($log), 2, 'two two-slot tests fill a four-slot pool');
};

# 7h. a live gate lease caps an iterate run's new starts to capacity - jobs, so
# the landing wave finds the box clear. Children already running finish; only
# new starts yield. Clearing the lease restores the role's allowance.
subtest 'an active gate lease caps an iterate suite' => sub {
	my $dir = tempdir(CLEANUP => 1);
	my $log = "$dir/pool.log";
	my @tests = map { write_pool_test("$dir/g$_.t", undef) } 1 .. 3;

	local $ENV{POOL_LOG} = $log;
	local $ENV{JAWNOS_IN_SUITE} = '';
	local $ENV{JAWNOS_TEST_SLOTS_DIR} = $dir;
	local $ENV{JAWNOS_TEST_SLOTS} = 4;
	local $ENV{JAWNOS_TEST_ROLE} = 'iterate';
	local $ENV{JAWNOS_TEST_RESERVE} = 1;

	ok(TestBudget::gate_write(3), 'the lease claims three of the four slots');
	unlink $log;
	my ($rc, $out) = run_engine('--jobs', 3, @tests);
	is($rc, 0, 'the run passes under the lease');
	is(max_concurrency($log), 1, 'only one child starts while the 3-job lease is live');

	TestBudget::gate_clear();
	unlink $log;
	($rc, $out) = run_engine('--jobs', 3, @tests);
	is($rc, 0, 'the run passes once the lease is cleared');
	is(max_concurrency($log), 3, 'the same tests reach three without the lease');
};

# 7h2. a landing suite's exclusive phase raises the lease to the whole pool so
# an iterate runner that is still iterating stops starting children and drains,
# instead of holding its capacity - jobs share until the suite times out
# (job 632: ticket 00005372 passed every test then failed as a suite timeout).
subtest 'a landing exclusive phase drains an iterating suite' => sub {
	my $dir = tempdir(CLEANUP => 1);
	my $elog = "$dir/exclusive.log";
	my $excl = "$dir/alone.t";
	open(my $fh, '>', $excl) or die "$excl: $!";
	print $fh <<'PERL';
# suite: exclusive
use Test::More;
open(my $f, '>>', $ENV{POOL_LOG}) or die $!;
print $f "s alone\n";
close $f;
select(undef, undef, undef, 0.2);
open(my $g, '>>', $ENV{POOL_LOG}) or die $!;
print $g "e alone\n";
close $g;
ok(1, 'exclusive ran');
done_testing;
PERL
	close $fh;
	my @iter = map { write_pool_test("$dir/iter$_.t", undef) } 1 .. 12;

	local $ENV{POOL_LOG} = $dir . '/pool.log';
	local $ENV{JAWNOS_IN_SUITE} = '';
	local $ENV{JAWNOS_TEST_SLOTS_DIR} = $dir;
	local $ENV{JAWNOS_TEST_SLOTS} = 4;
	local $ENV{JAWNOS_TEST_RESERVE} = 1;
	local $ENV{JAWNOS_LAND_JOBS} = 2;

	# The lander's lease: 2 of the 4 slots, so an iterate runner may keep 2.
	ok(TestBudget::gate_write(2), 'the lander holds the 2-job lease');
	local $ENV{JAWNOS_TEST_ROLE} = 'iterate';
	my $iter_pid = fork();
	die "fork: $!" unless defined $iter_pid;
	if (!$iter_pid) {
		my @t = ($dir, @iter);
		my ($rc) = run_engine('--jobs', 2, @iter);
		POSIX::_exit($rc);
	}
	# let the iterate runner start its first children and hold its share
	select(undef, undef, undef, 0.6);
	$ENV{JAWNOS_TEST_ROLE} = 'land';
	$ENV{POOL_LOG} = $elog;
	my ($rc, $out) = run_engine('--jobs', 2, '--suite-timeout', 12, $excl);
	kill 'TERM', $iter_pid;
	waitpid($iter_pid, 0);
	TestBudget::gate_clear();

	is($rc, 0, 'the landing exclusive test runs while an iterate suite is still iterating') or diag($out);
	is_deeply([ map { /^([se])/ ? $1 : () } slurp_lines($elog) ], [qw(s e)],
		'the exclusive test started and finished');
};

sub slurp_lines {
	my ($file) = @_;
	open(my $fh, '<', $file) or return ();
	my @l = map { chomp; $_ } <$fh>;
	close $fh;
	return @l;
}

# 8. the engine actually runs tests, and a failure is a failure
subtest 'the fork engine reports pass and failure' => sub {
	my $dir = tempdir(CLEANUP => 1);
	my $pass = "$dir/pass.t";
	my $fail = "$dir/fail.t";
	my $dies = "$dir/dies.t";
	for my $spec ([$pass, 'ok(1, \'fine\')'], [$fail, 'ok(0, \'broken\')']) {
		open(my $fh, '>', $spec->[0]) or die "$spec->[0]: $!";
		print $fh "use Test::More;\n$spec->[1];\ndone_testing;\n";
		close $fh;
	}
	open(my $dh, '>', $dies) or die "$dies: $!";
	print $dh "use Test::More;\nok(1, 'before');\ndie \"boom\\n\";\n";
	close $dh;

	my ($rc, $out) = run_engine($pass);
	is($rc, 0, 'a passing test exits 0');
	like($out, qr/pass\.t\s+ok/, 'and is reported ok');

	# one run with all three: a failure must fail the run, the passing test
	# must still pass, and a die must show its error
	($rc, $out) = run_engine($pass, $fail, $dies);
	isnt($rc, 0, 'a failure in any file fails the run');
	like($out, qr/pass\.t\s+ok/, 'the passing test still passes');
	like($out, qr/fail\.t\s+FAIL/, 'the failing test is reported FAIL');
	like($out, qr/not ok 1 - broken/, 'the failing assertion is printed');
	like($out, qr/boom/, 'a test that dies shows its error');
};

# 8a2. the runner writes its done/total counter where the landing coordinator
# can read it while the suite runs.
subtest 'the runner writes its test progress' => sub {
	my $dir = tempdir(CLEANUP => 1);
	my $one = "$dir/one.t";
	my $two = "$dir/two.t";
	for my $p ($one, $two) {
		open(my $fh, '>', $p) or die "$p: $!";
		print $fh "use Test::More; ok(1, 'fine'); done_testing;\n";
		close $fh;
	}
	my $progress = "$dir/progress.json";
	local $ENV{JAWNOS_TEST_PROGRESS_FILE} = $progress;
	my ($rc, $out) = run_engine('--no-pool', '--jobs', 1, $one, $two);
	is($rc, 0, 'the run passes') or diag($out);
	ok(-f $progress, 'the runner wrote its progress file');
	open(my $pfh, '<:raw', $progress) or die "$progress: $!";
	local $/;
	my $raw = <$pfh>;
	close $pfh;
	my $rec = eval { JSON::PP->new->decode($raw // '') } || {};
	is($rec->{'done'}, 2, 'and reports both finished tests');
	is($rec->{'total'}, 2, 'out of the selection size');
};

# 8b. a test that runs past the limit is killed and reported, not waited out:
# the landing coordinator can wait a whole wave on one file, and a recursion
# in one grew to 8 GB and wedged ten agents (2026-12).
subtest 'a hung test is killed at the per-test timeout' => sub {
	my $dir = tempdir(CLEANUP => 1);
	my $slow = "$dir/slow.t";
	open(my $fh, '>', $slow) or die "$slow: $!";
	print $fh "use Test::More;\nok(1, 'before the sleep');\nsleep 60;\ndone_testing;\n";
	close $fh;

	my $started = time();
	my ($rc, $out) = run_engine('--test-timeout', '1', $slow);
	my $elapsed = time() - $started;
	isnt($rc, 0, 'a timed-out test fails the run');
	like($out, qr/slow\.t\s+TIMEOUT/, 'the file is reported TIMEOUT');
	like($out, qr/timed out after 1 s/, 'the excerpt names the limit');
	cmp_ok($elapsed, '<', 30, 'the run returns instead of waiting out the sleep');
};

# 8c. a test that forks a helper and kills it must not signal its siblings: the
# runner's INT/TERM handler closes over the sibling pids it knew at fork time,
# so a test child that inherited it broadcast TERM to every neighbour.
subtest 'a test that kills its forked helper leaves its sibling alone' => sub {
	my $dir = tempdir(CLEANUP => 1);
	my $sibling = "$dir/sibling.t";
	my $helper = "$dir/helper.t";
	my $mark = "$dir/sibling-alive.txt";
	open(my $sfh, '>', $sibling) or die "$sibling: $!";
	print $sfh <<'PERL';
use Test::More;
select(undef, undef, undef, 0.8);
open(my $f, '>', $ENV{SIBLING_MARK}) or die $!;
print $f "alive\n";
close $f;
ok(1, 'sibling survived');
done_testing;
PERL
	close $sfh;
	open(my $hfh, '>', $helper) or die "$helper: $!";
	print $hfh <<'PERL';
use Test::More;
use POSIX ();
select(undef, undef, undef, 0.2);
my $pid = fork();
die "fork: $!" unless defined $pid;
if (!$pid) { sleep 30; POSIX::_exit(0); }
select(undef, undef, undef, 0.2);
kill 'TERM', $pid;
waitpid($pid, 0);
ok(1, 'killed its helper');
done_testing;
PERL
	close $hfh;

	local $ENV{SIBLING_MARK} = $mark;
	my ($rc, $out) = run_engine('--no-pool', '--jobs', 2, $sibling, $helper);
	is($rc, 0, 'the run passes') or diag($out);
	like($out, qr/sibling\.t\s+ok/, 'the sibling test still passes');
	like($out, qr/helper\.t\s+ok/, 'the helper test passes');
	ok(-f $mark && -s $mark, 'the sibling ran to completion after the helper killed its child');
};

# 9. a worktree is seeded before the engine runs (config.json, test database)
{
	open(my $fh, '<', $runner) or die "$runner: $!";
	local $/;
	my $source = <$fh>;
	close $fh;
	like($source, qr/worktree_seed\.pl/,
		'the runner seeds a worktree before it starts the engine');
}

# --- the commit stamp --------------------------------------------------------
# The box auto-updates: a watcher pulls into the checkout and restarts the app,
# sometimes while a suite runs. The summary names the commit the run started on,
# and a HEAD that moves under the run is warned about without failing a green
# run. A stand-in git answers HEAD from a per-probe file, so both cases are
# exercised without this checkout's refs ever moving; every other subcommand is
# the real git, which the front door needs to seed a worktree.

sub write_pass {
	my ($dir, $name) = @_;
	my $path = "$dir/$name";
	open(my $fh, '>', $path) or die "$path: $!";
	print $fh "use Test::More;\nok(1, 'fine');\ndone_testing;\n";
	close $fh;
	return $path;
}

sub repo_head {
	open(my $fh, '-|', 'git', '-C', "$FindBin::Bin/..", 'rev-parse', '--short', 'HEAD')
		or return '';
	my $out = <$fh>;
	close $fh;
	chomp $out if defined $out;
	return defined $out && $out =~ /^[0-9a-f]{4,40}$/ ? $out : '';
}

# Returns the bin dir to prepend to PATH, or undef when the test cannot stand
# in for git. Answers live in $JAWNOS_FAKE_GIT_HEAD.1, .2, ... - one per probe.
sub fake_git {
	my ($dir) = @_;
	my $real = '';
	for my $path (split /:/, ($ENV{PATH} // '')) {
		next unless length $path && -f "$path/git" && -x "$path/git";
		$real = "$path/git" if "$path/git" =~ m{^[\w./+-]+$};
		last if $real;
	}
	return undef unless $real;

	my $bin = "$dir/bin";
	mkdir $bin or return undef;
	my $script = <<'SH';
#!/bin/sh
case " $* " in
*" rev-parse "*" HEAD "*)
	n=$(cat "$JAWNOS_FAKE_GIT_HEAD.n" 2>/dev/null || echo 0)
	n=$((n + 1))
	echo "$n" > "$JAWNOS_FAKE_GIT_HEAD.n"
	if [ -f "$JAWNOS_FAKE_GIT_HEAD.$n" ]; then
		cat "$JAWNOS_FAKE_GIT_HEAD.$n"
		exit 0
	fi
	echo "fatal: not a git repository (or any of the parent directories): .git" >&2
	exit 128
	;;
esac
exec REAL_GIT "$@"
SH
	$script =~ s{REAL_GIT}{$real};
	open(my $fh, '>', "$bin/git") or return undef;
	print $fh $script;
	close $fh;
	chmod 0755, "$bin/git" or return undef;
	return $bin;
}

# 10. every run names the commit it tested, on the summary line
subtest 'the summary names the commit the run tested' => sub {
	my $dir = tempdir(CLEANUP => 1);
	my ($rc, $out) = run_engine(write_pass($dir, 'pass.t'));
	is($rc, 0, 'a passing run exits 0');
	like($out, qr/s wallclock \(HEAD [0-9a-f]{4,40}\)\n/,
		'the summary carries the short HEAD');
	my $head = repo_head();
	if (length $head) {
		like($out, qr/\(HEAD \Q$head\E\)/, "and it is this checkout's HEAD ($head)");
	}
	unlike($out, qr/\bWARNING\b/, 'one tree, so no warning');
};

# 11. a pull landing under the suite is named, and does not fail the run
subtest 'a run that spans two commits warns and still passes' => sub {
	my $dir = tempdir(CLEANUP => 1);
	my $bin = fake_git($dir) or plan skip_all => 'no git on PATH to stand in for';
	for my $spec ([1, 'a1b2c3d'], [2, 'e5f6a7b']) {
		open(my $fh, '>', "$dir/HEAD.$spec->[0]") or die "$dir/HEAD.$spec->[0]: $!";
		print $fh "$spec->[1]\n";
		close $fh;
	}

	local $ENV{PATH} = "$bin:$ENV{PATH}";
	local $ENV{JAWNOS_FAKE_GIT_HEAD} = "$dir/HEAD";
	my ($rc, $out, $err) = run_engine_split(write_pass($dir, 'pass.t'));
	is($rc, 0, 'a green run stays green when HEAD moves');
	like($out, qr/\(HEAD a1b2c3d\)/, 'the summary names the commit the run started on');
	like($err, qr/\bWARNING\b/, 'the move is warned about on STDERR');
	like($err, qr/a1b2c3d/, 'the warning names the starting commit');
	like($err, qr/e5f6a7b/, 'and the one it finished on');
	like($err, qr/span two trees/, 'and says the results span two trees');
	unlike($out, qr/\bWARNING\b/, 'stdout stays parseable');
};

# 12. an unreadable HEAD is said out loud, quietly, and is not fatal
subtest 'an unreadable HEAD is reported as unknown, not fatal' => sub {
	my $dir = tempdir(CLEANUP => 1);
	my $bin = fake_git($dir) or plan skip_all => 'no git on PATH to stand in for';

	local $ENV{PATH} = "$bin:$ENV{PATH}";
	local $ENV{JAWNOS_FAKE_GIT_HEAD} = "$dir/HEAD";    # no .1 answer exists
	my ($rc, $out, $err) = run_engine_split(write_pass($dir, 'pass.t'));
	is($rc, 0, 'the suite still runs without a readable HEAD');
	like($out, qr/s wallclock \(HEAD unknown\)/, 'the summary says the tree is unknown');
	unlike($err, qr/fatal:/, "git's complaint is not leaked into the run");
	unlike($out, qr/\bWARNING\b/, 'nothing to warn about');
};

# 13. nightly tests are opt-in, but naming one always runs it
subtest 'nightly tests are opt-in' => sub {
	my $dir = tempdir(CLEANUP => 1);
	my $plain   = "$dir/plain.t";
	my $nightly = "$dir/nightly.t";
	open(my $fh, '>', $plain) or die "$plain: $!";
	print $fh "use Test::More;\nok(1, 'plain');\ndone_testing;\n";
	close $fh;
	open(my $nh, '>', $nightly) or die "$nightly: $!";
	print $nh "# suite: nightly\nuse Test::More;\nok(1, 'nightly');\ndone_testing;\n";
	close $nh;

	my ($rc, $out) = run_engine($dir);
	is($rc, 0, 'a directory run exits 0');
	like($out, qr/plain\.t\s+ok/, 'the plain test runs');
	unlike($out, qr/nightly\.t/, 'the nightly test is skipped without --nightly');

	($rc, $out) = run_engine('--nightly', $dir);
	is($rc, 0, '--nightly exits 0');
	like($out, qr/plain\.t\s+ok/, '--nightly still runs the plain test');
	like($out, qr/nightly\.t\s+ok/, '--nightly runs the nightly test');

	($rc, $out) = run_engine($nightly);
	is($rc, 0, 'naming the nightly file exits 0 without --nightly');
	like($out, qr/nightly\.t\s+ok/, 'naming the nightly file runs it');

	($rc, $out) = dry('--nightly', $dir);
	like($out, qr/--nightly/, '--dry-run shows --nightly');
};

# 14. the shared slot pool never runs more tests than its capacity
subtest 'the shared slot pool caps concurrency' => sub {
	my $dir   = tempdir(CLEANUP => 1);
	my $slots = tempdir(CLEANUP => 1);
	my $log   = "$dir/pool.log";
	my @tests;
	for my $i (1 .. 4) {
		my $t = "$dir/slow$i.t";
		open(my $fh, '>', $t) or die "$t: $!";
		print $fh <<'PERL';
use Test::More;
open(my $f, '>>', $ENV{POOL_LOG}) or die $!;
print $f "s $$\n";
close $f;
select(undef, undef, undef, 0.15);
open(my $g, '>>', $ENV{POOL_LOG}) or die $!;
print $g "e $$\n";
close $g;
ok(1, 'fine');
done_testing;
PERL
		close $fh;
		push @tests, $t;
	}

	local $ENV{POOL_LOG} = $log;
	local $ENV{JAWNOS_TEST_SLOTS_DIR} = $slots;
	local $ENV{JAWNOS_TEST_SLOTS} = 1;
	local $ENV{JAWNOS_IN_SUITE} = '';
	my ($rc, $out) = run_engine('--jobs', 4, @tests);
	is($rc, 0, 'the run passes');

	my @events;
	if (open(my $fh, '<', $log)) {
		@events = map { chomp; $_ } <$fh>;
		close $fh;
	}
	is(scalar(@events), 8, 'every test recorded a start and an end');
	my ($running, $max) = (0, 0);
	for my $event (@events) {
		$running++ if $event =~ /^s /;
		$running-- if $event =~ /^e /;
		$max = $running if $running > $max;
	}
	is($max, 1, 'with one slot only one test runs at a time');
};

# 15. two runs share one pool instead of each starting its own children
subtest 'two concurrent runs share the pool' => sub {
	my $dir   = tempdir(CLEANUP => 1);
	my $slots = tempdir(CLEANUP => 1);
	my @tests = map { write_pass($dir, "p$_.t") } 1 .. 3;

	local $ENV{JAWNOS_TEST_SLOTS_DIR} = $slots;
	local $ENV{JAWNOS_TEST_SLOTS} = 2;
	local $ENV{JAWNOS_IN_SUITE} = '';

	my @pids;
	for my $run (1 .. 2) {
		my $pid = fork();
		die "fork: $!" unless defined $pid;
		if (!$pid) {
			exec($^X, $runner, '--jobs', 3, @tests) or POSIX::_exit(127);
		}
		push @pids, $pid;
	}
	my $ok = 1;
	for my $pid (@pids) {
		waitpid($pid, 0);
		$ok = 0 if $?;
	}
	ok($ok, 'both runs pass');
	my @slot_files = glob("$slots/slot-*");
	is(scalar(@slot_files), 2, 'both runs used the one shared two-slot pool');
};

# 16. a suite started from inside a test must not pool: the outer suite is
# already holding slots, so a nested run that waited for one would deadlock
subtest 'a nested run bypasses the pool' => sub {
	my $dir   = tempdir(CLEANUP => 1);
	my $slots = "$dir/never-created";
	local $ENV{JAWNOS_TEST_SLOTS_DIR} = $slots;
	local $ENV{JAWNOS_IN_SUITE} = 1;
	my ($rc, $out) = run_engine(write_pass($dir, 'pass.t'));
	is($rc, 0, 'the nested run passes');
	ok(!-e $slots, 'and does not create or touch the shared pool');
};

# 17. test children yield to the house at the requested nice level
subtest 'test children run at the requested nice level' => sub {
	my $dir = tempdir(CLEANUP => 1);
	my $log = "$dir/nice.log";
	my $t   = "$dir/priority.t";
	open(my $fh, '>', $t) or die "$t: $!";
	print $fh <<'PERL';
use Test::More;
my $nice = 'none';
if (open(my $s, '<', '/proc/self/stat')) {
	my $line = <$s>;
	close $s;
	$line =~ s/^.*\)\s+//;   # drop pid and (comm), which may contain spaces
	my @f = split ' ', ($line // '');
	$nice = $f[16] if defined $f[16];
}
open(my $f, '>', $ENV{NICE_LOG}) or die $!;
print $f "$nice\n";
close $f;
ok(1, 'fine');
done_testing;
PERL
	close $fh;

	local $ENV{NICE_LOG} = $log;
	local $ENV{JAWNOS_TEST_SLOTS_DIR} = tempdir(CLEANUP => 1);
	local $ENV{JAWNOS_IN_SUITE} = '';
	my ($rc, $out) = run_engine('--nice', 15, $t);
	is($rc, 0, 'the run passes');

	my $n = '';
	if (open(my $fh, '<', $log)) {
		$n = <$fh> // '';
		chomp $n;
		close $fh;
	}
	SKIP: {
		skip '/proc/self/stat is not available here', 1 if $n eq 'none';
		cmp_ok($n, '>=', 15, 'the child runs at nice 15 or lower priority');
	}
};

# 18. an exclusive test runs after the parallel phase, never beside a sibling
subtest 'exclusive tests run alone' => sub {
	my $dir  = tempdir(CLEANUP => 1);
	my $log  = "$dir/order.log";
	my $body = <<'PERL';
use Test::More;
open(my $f, '>>', $ENV{ORDER_LOG}) or die $!;
print $f "s NAME\n";
close $f;
select(undef, undef, undef, 0.15);
open(my $g, '>>', $ENV{ORDER_LOG}) or die $!;
print $g "e NAME\n";
close $g;
ok(1, 'fine');
done_testing;
PERL

	my @tests;
	for my $spec ([normal1 => ''], [normal2 => ''],
		[exclusive1 => "# suite: exclusive\n"],
		[exclusive2 => "# suite: exclusive\n"]) {
		my ($name, $header) = @$spec;
		my $t = "$dir/$name.t";
		open(my $fh, '>', $t) or die "$t: $!";
		print $fh $header;
		(my $text = $body) =~ s/NAME/$name/g;
		print $fh $text;
		close $fh;
		push @tests, $t;
	}

	local $ENV{ORDER_LOG} = $log;
	local $ENV{JAWNOS_TEST_SLOTS_DIR} = tempdir(CLEANUP => 1);
	local $ENV{JAWNOS_TEST_SLOTS} = 8;
	local $ENV{JAWNOS_IN_SUITE} = '';
	my ($rc, $out) = run_engine('--jobs', 4, @tests);
	is($rc, 0, 'the run passes');

	my @events;
	if (open(my $fh, '<', $log)) {
		@events = map { chomp; $_ } <$fh>;
		close $fh;
	}
	is(scalar(@events), 8, 'every test recorded a start and an end');

	my ($last_normal_end, $first_exclusive_start) = (-1, -1);
	for my $i (0 .. $#events) {
		$last_normal_end = $i if $events[$i] =~ /^e normal/;
		if ($first_exclusive_start < 0 && $events[$i] =~ /^s exclusive/) {
			$first_exclusive_start = $i;
		}
	}
	cmp_ok($first_exclusive_start, '>', $last_normal_end,
		'exclusive work starts after the parallel phase');

	my @exclusive = grep { /^[se] exclusive/ } @events;
	is_deeply([ map { (split / /)[0] } @exclusive ], [qw(s e s e)],
		'the exclusive tests run one at a time');
};

done_testing();

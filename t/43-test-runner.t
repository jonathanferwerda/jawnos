# tests-for: scripts/run_tests.pl scripts/run_tests_fork.pl
# covers:    the suite runner - the fork engine, its job cap, the shared slot
#            pool, the per-test timeout that kills a hung file, the prove
#            fallback, the nightly opt-in, and the commit stamp that names the
#            tree a run actually tested

use strict;
use warnings;

use FindBin;
use lib "$FindBin::Bin/lib", "t/lib";
use File::Temp qw(tempdir);
use IPC::Open3 qw(open3);
use POSIX ();
use Symbol qw(gensym);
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

sub detected_cores {
	for my $cmd ('nproc', 'getconf _NPROCESSORS_ONLN') {
		my $n = qx{$cmd 2>/dev/null};
		chomp $n;
		return $n if defined $n && $n =~ /^\d+$/ && $n > 0;
	}
	return undef;
}

my $cores = detected_cores();

# 1. bare invocation: the fork engine, parallel, capped at 8, defaulting to t/
my ($rc, $out) = dry();
is($rc, 0, 'the runner exits cleanly');
like($out, qr{^\S*perl scripts/run_tests_fork\.pl --jobs (\d+) t\n$},
	'bare run uses the fork engine and defaults to t/');
my ($jobs) = $out =~ /--jobs (\d+)/;
my $expected = defined $cores && $cores < 8 ? $cores : 8;
is($jobs, $expected, "the default job count is min(8, cores) (cores=$cores)");

# 2. --serial turns parallel off
($rc, $out) = dry('--serial');
like($out, qr{^\S*perl scripts/run_tests_fork\.pl --serial t\n$},
	'--serial drops the job flag');

# 3. an explicit job count passes through, clamped to the cores
($rc, $out) = dry('--jobs=3');
like($out, qr{^\S*perl scripts/run_tests_fork\.pl --jobs 3 t\n$}, '--jobs=3 is honoured');

if (defined $cores) {
	($rc, $out) = dry('--jobs', $cores + 40);
	my ($asked) = $out =~ /--jobs (\d+)/;
	is($asked, $cores, 'a job count above the core count is clamped');
}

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

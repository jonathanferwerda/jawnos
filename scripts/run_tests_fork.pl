#!/usr/bin/perl

# Run the regression suite in forked children from one boot.
#
# `prove` starts a Perl process per test file, and each one re-loads
# subroutines.pl (about half a second, ~50s of CPU across the suite). This
# runner boots the harness once, then forks one child per test file. The child
# inherits the loaded app, gets its own copy-on-write address space, and runs
# exactly as it would under prove - the same Test::More output, captured to a
# temp file and parsed here.
#
#   perl scripts/run_tests_fork.pl                 every t/*.t, min(8, cores) at once
#   perl scripts/run_tests_fork.pl --jobs 4        a specific job count
#   perl scripts/run_tests_fork.pl --serial        one test at a time
#   perl scripts/run_tests_fork.pl --nightly       include `# suite: nightly` tests
#   perl scripts/run_tests_fork.pl --test-timeout 300   kill a test past 5 minutes
#   perl scripts/run_tests_fork.pl -v t/01-names.t verbose TAP
#   perl scripts/run_tests_fork.pl t/01-names.t t/02-formatters.t
#
# A test whose first 40 lines carry `# suite: nightly` is skipped when a
# directory is expanded (the default target included), unless --nightly is
# given. A file named on the command line always runs, with or without it.
#
# A test whose first 40 lines carry `# suite: exclusive` runs after the parallel
# phase, one at a time, so no sibling is computing while it runs. It is a last
# resort for a test that genuinely cannot be made deterministic; fixing the race
# is still the first answer (t/README.md). The shared pool still bounds the other
# suites on the box, so an exclusive test is not guaranteed the whole machine.
#
# Every run names the short commit it started on, on the same summary line as
# the file and assertion counts, and warns on stderr if HEAD moved under it (the
# auto-updater pulling mid-suite). The tests that ran still pass; the results,
# though, belong to neither commit alone, so they are not attributed to one.
#
# This is what scripts/run_tests.pl uses. `prove -l t` still works if you want
# the old path (scripts/run_tests.pl --prove).
#
# A test that hangs must not hold the queue: the landing coordinator waits a
# whole wave on one file, and an unbounded child is how a recursion in a test
# grew to 8 GB and wedged ten agents (2026-12). Each child runs in its own
# process group and is killed after --test-timeout seconds (default 600, 0
# disables) and reported as TIMEOUT, so the suite fails fast instead of blocking.
#
# `--slots N` (or JAWNOS_TEST_SLOTS) bounds how many test children every suite
# on the box runs at once. Each child holds one slot for its whole life, and the
# slots live in one per-user directory, so two agents iterating at the same time
# share min(8, cores) children instead of each starting that many. A lone run on
# an idle box is unchanged: the default capacity is the same count it already
# used, and only overlapping runs share it. A suite started from inside a test
# (t/43 runs this runner) sees JAWNOS_IN_SUITE and skips the pool, so nested runs
# cannot deadlock on slots the outer suite is holding. `--no-pool` turns it off.
#
# `--nice N` (default 10, `--nice 0` disables) lowers each child's CPU priority
# by N, so the editor, the manager and the websocket win while a suite runs. It
# changes nothing on an idle box; it only decides who goes first when the box is
# busy. POSIX::nice is additive, so the child ends up N below the runner.
#
# Each child gets `$0` and `$FindBin::Bin` pointed at its own test file, so the
# `use lib "$FindBin::Bin/lib"` line every test opens with still resolves.
# Nothing is shared after the fork: a test that chdirs, localises %ENV, or opens
# a socket cannot affect its siblings.

use strict;
use warnings;

use Cwd qw(abs_path getcwd);
use Fcntl qw(:flock);
use File::Basename qw(dirname basename);
use File::Path qw(make_path);
use File::Spec ();
use File::Temp qw(tempfile);
use FindBin ();
use Getopt::Long qw(GetOptions);
use POSIX ();
use Time::HiRes qw(time sleep);

my $MAX_JOBS = 8;

my $root = abs_path("$FindBin::Bin/..");
die "run_tests_fork: cannot find the repo root\n"
	unless defined $root && -f "$root/perl/subroutines.pl";
chdir $root or die "run_tests_fork: chdir $root: $!\n";
$ENV{JAWNOS_ROOT} = $root;

# A pre-push hook exports GIT_DIR (and friends) to the suite. Every test that
# builds a throwaway git repo would inherit it, and `git -C <temp>` would act on
# this checkout. Start every run with the git environment cleared.
delete @ENV{qw(GIT_DIR GIT_WORK_TREE GIT_INDEX_FILE GIT_OBJECT_DIRECTORY GIT_COMMON_DIR)};

# The box auto-updates: a git watcher pulls and restarts the app, sometimes while
# a suite is mid-flight. One run that began on one commit and ended on another
# still prints one summary, and that summary is then credited to whichever
# commit happened to be HEAD. Stamp the tree here, stamp it again once the last
# child is reaped, and say so when the two disagree.
my $head_before = head_commit();

my ($jobs, $serial, $verbose, $quiet, $nightly, $slots, $no_pool, $nice);
# A per-test wall-clock limit. 600 s is several times the slowest test on a
# loaded box, so a legitimate run never reaches it; it is the backstop that turns
# a hung child into a failure instead of a suite that never returns.
my $test_timeout = (defined $ENV{'JAWNOS_TEST_TIMEOUT'} && $ENV{'JAWNOS_TEST_TIMEOUT'} =~ /^\d+$/)
	? $ENV{'JAWNOS_TEST_TIMEOUT'} : 600;
GetOptions(
	'jobs=s'        => \$jobs,
	'slots=s'       => \$slots,
	'nice=s'        => \$nice,
	'test-timeout=s' => \$test_timeout,
	'no-test-timeout' => sub { $test_timeout = 0 },
	'no-pool'       => \$no_pool,
	'serial'        => sub { $serial = 1 },
	'nightly'       => \$nightly,
	'verbose|v'     => \$verbose,
	'quiet'         => \$quiet,
	'help|h'        => sub { usage(); exit 0 },
) or do { usage(); exit 2 };

if (defined $jobs && $jobs !~ /^\d+$/) {
	print STDERR "run_tests_fork: --jobs needs a positive number\n";
	exit 2;
}
if (defined $jobs && $jobs < 1) {
	print STDERR "run_tests_fork: --jobs needs a positive number\n";
	exit 2;
}
if (defined $slots && $slots !~ /^\d+$/) {
	print STDERR "run_tests_fork: --slots needs a positive number\n";
	exit 2;
}
if (defined $slots && $slots < 1) {
	print STDERR "run_tests_fork: --slots needs a positive number\n";
	exit 2;
}
$nice = 10 unless defined $nice;
if ($nice !~ /^\d+$/ || $nice > 20) {
	print STDERR "run_tests_fork: --nice needs a number from 0 to 20\n";
	exit 2;
}
if ($test_timeout !~ /^\d+$/) {
	print STDERR "run_tests_fork: --test-timeout needs a number of seconds (0 disables)\n";
	exit 2;
}
$serial = 1 if defined $jobs && $jobs == 1;
$jobs = 1 if $serial;

my $cores = cores();
if (!defined $jobs) {
	$jobs = defined $cores ? $cores : 4;
	$jobs = $MAX_JOBS if $jobs > $MAX_JOBS;
	$jobs = 1 if $jobs < 1;
}

# --- the shared slot pool ----------------------------------------------------
# One per-user pool of slots, shared by every suite on the box. A child holds a
# slot for its whole test, so a scoped run still interleaves with a full suite
# as that suite's children finish. The default capacity is the same
# min(MAX_JOBS, cores) a lone suite already used, so an idle box is no slower;
# only overlapping runs share it. flock drops a slot when its holder dies, so a
# killed runner cannot leak one. A nested run (a test starting this runner) sees
# JAWNOS_IN_SUITE set by the child below and does not pool.
my (@slot_fh, $pool_dir, $pool_capacity, $pool_on);
if (!$no_pool && !$ENV{'JAWNOS_IN_SUITE'}) {
	my $default = defined $cores ? $cores : 4;
	$default = $MAX_JOBS if $default > $MAX_JOBS;
	my $capacity = defined $slots ? $slots
		: (defined $ENV{'JAWNOS_TEST_SLOTS'}
			&& $ENV{'JAWNOS_TEST_SLOTS'} =~ /^\d+$/
			&& $ENV{'JAWNOS_TEST_SLOTS'} > 0)
			? $ENV{'JAWNOS_TEST_SLOTS'}
			: $default;
	$capacity = 1 if $capacity < 1;

	$pool_dir = test_slots_dir();
	eval { make_path($pool_dir) };
	if (-d $pool_dir) {
		my (@fh, $ok);
		$ok = 1;
		for my $i (0 .. $capacity - 1) {
			my $fh = open_slot($i, $pool_dir);
			if (!$fh) { $ok = 0; last }
			push @fh, $fh;
		}
		if ($ok) {
			@slot_fh      = @fh;
			$pool_capacity = $capacity;
			$pool_on       = 1;
		}
	}
	print STDERR "run_tests_fork: the shared slot pool at $pool_dir is unavailable; running without it\n"
		unless $pool_on;
}
my $limit = ($pool_on && $pool_capacity < $jobs) ? $pool_capacity : $jobs;

# --- the test list -----------------------------------------------------------

my @targets = @ARGV ? @ARGV : ('t');
my @tests;
for my $target (@targets) {
	my $path = $target =~ m{^/} ? $target : "$root/$target";
	$path = abs_path($path) // $path;
	if (-d $path) {
		# A directory is the opt-in boundary: nightly work is left to the
		# nightly suite unless --nightly asks for it.
		push @tests, grep { $nightly || !is_nightly($_) } sort glob("$path/*.t");
	}
	elsif (-f $path) { push @tests, $path }
	else             { print STDERR "run_tests_fork: no such test: $target\n"; exit 2 }
}
my %seen;
@tests = grep { !$seen{$_}++ } @tests;
if (!@tests) {
	print STDERR "run_tests_fork: no test files matched\n";
	exit 2;
}

# Longest first: a 10-second test started last sets the wall time even when
# every other job is idle. Durations from the previous run are a hint only;
# an unknown test sorts after the known ones.
my %hint = read_hints();
@tests = sort { ($hint{$b} // 0) <=> ($hint{$a} // 0) } @tests;

# A test marked `# suite: exclusive` runs alone after the parallel phase. It is
# the escape hatch for a timing test that cannot be made to wait on its
# condition; fixing the race is still the first answer.
my (@parallel, @exclusive);
for my $test (@tests) {
	if (is_exclusive($test)) { push @exclusive, $test }
	else                     { push @parallel, $test }
}

# --- boot once ---------------------------------------------------------------

# `use JawnOSTest` in a test must see this same load, so the module is required
# under the name that is on @INC (not by its absolute path).
unshift @INC, "$root/t/lib";
my $booted = eval { require 'JawnOSTest.pm'; 1 };
if (!$booted) {
	print STDERR "run_tests_fork: cannot boot the test harness: $@\n";
	exit 2;
}

# Booting JawnOSTest above swept abandoned scratch first (see _setup): the sweep
# has to happen before the harness asks tmpfs for its sandbox, or a full tmpfs
# stops the cleanup that would fix it. A dir whose stamped pid is dead goes now;
# a dir whose stamp never landed waits out a short grace, and any dir a live
# process names or still owns is left for the run using it.

# --- run ---------------------------------------------------------------------

my $started = time();
my (%running, @failed, @passed, %durations);

# Each child is its own process group so a timeout can stop what it spawned;
# that also takes it out of the terminal's foreground group, so a Ctrl-C must be
# forwarded or the runner would exit and leave the tests running.
$SIG{'INT'} = $SIG{'TERM'} = sub {
	signal_child($_, 'TERM') for keys %running;
	exit 1;
};
my $assertions = 0;

run_batch($limit, @parallel);
run_batch(1, @exclusive) if @exclusive;

my $wall = time() - $started;
write_hints(%durations);

# --- say it ------------------------------------------------------------------

# The second stamp, taken before anything is printed so the warning cannot lag
# the numbers it is about.
my $head_after = head_commit();

if (@failed) {
	for my $f (@failed) {
		print "\n--- $f->{'display'} failed\n";
		print failure_excerpt($f);
	}
	print "\n";
}
# The commit stays on the existing summary line, after the numbers, so a
# reader grepping "N files, N assertions" is unaffected and every run names
# the tree it tested - an unknown tree is said out loud, never guessed.
printf "%d files, %d assertions, %.1f s wallclock (HEAD %s)\n",
	scalar(@tests), $assertions, $wall,
	(length $head_before ? $head_before : 'unknown');
print @failed ? "Result: FAIL (" . scalar(@failed) . " test file(s))\n"
              : "Result: PASS\n";

# A moved HEAD is a warning, not a failure: the tests that ran did pass. It is
# the attribution that is wrong, and only the person reading can decide what the
# result is worth, so both trees are named.
if (length $head_before && length $head_after && $head_after ne $head_before) {
	print STDERR "\nrun_tests_fork: WARNING: HEAD moved during this run: $head_before -> $head_after\n",
		"run_tests_fork: WARNING: these results span two trees; do not attribute them to either commit alone.\n";
}

exit(@failed ? 1 : 0);

# --- helpers -----------------------------------------------------------------

# A test declares itself nightly with `# suite: nightly` in its first 40
# lines. Only a directory expansion consults this; an explicit file target is
# never dropped, so naming one runs it whether or not --nightly is given.
sub is_nightly {
	my ($file) = @_;
	open(my $fh, '<', $file) or return 0;
	my $line_no = 0;
	while (defined(my $line = <$fh>)) {
		return 1 if $line =~ /^\s*#\s*suite:\s*nightly\b/;
		last if ++$line_no >= 40;
	}
	return 0;
}

# A test declares itself exclusive with `# suite: exclusive` in its first 40
# lines. It runs in the serial second phase, after every parallel test is done.
sub is_exclusive {
	my ($file) = @_;
	open(my $fh, '<', $file) or return 0;
	my $line_no = 0;
	while (defined(my $line = <$fh>)) {
		return 1 if $line =~ /^\s*#\s*suite:\s*exclusive\b/;
		last if ++$line_no >= 40;
	}
	return 0;
}

# Drain one batch. The file-scoped %running is the whole run's child table, so a
# batch is finished only when its queue and every child are gone.
sub run_batch {
	my ($limit, @batch) = @_;
	my @queue = @batch;
	while (@queue || keys %running) {
		while (@queue && keys(%running) < $limit) {
			my $slot = $pool_on ? acquire_slot() : undef;
			last if $pool_on && !defined $slot;
			start_test(shift @queue, $slot);
		}

		# No child of ours is running but tests remain: every slot is held by another
		# suite. Give it a moment and try again instead of spinning.
		if (!keys %running) {
			sleep 0.05;
			next;
		}

		# Reap without blocking: a per-test timeout has to wake this loop even
		# when no child has finished. A blocking waitpid(-1, 0) would sleep
		# through exactly the case the timeout exists to catch.
		my $pid = waitpid(-1, POSIX::WNOHANG());
		if ($pid > 0) {
			if (my $result = delete $running{$pid}) {
				finish_test($result, $?);
			}
			next;
		}
		if ($pid < 0) {
			# No child left to reap though the table has entries; do not spin.
			finish_test(delete $running{$_}, $?) for sort keys %running;
			next;
		}

		# Nothing finished. Kill any child past its limit; escalate to KILL after
		# a short grace so it can flush TAP and exit on its own.
		if ($test_timeout > 0) {
			my $now = time();
			for my $child (sort keys %running) {
				my $r = $running{$child};
				if (!$r->{'timed_out'} && $now - $r->{'start'} >= $test_timeout) {
					$r->{'timed_out'} = 1;
					$r->{'kill_at'}   = $now;
					signal_child($child, 'TERM');
				}
				elsif ($r->{'timed_out'} && !$r->{'killed'} && $now - $r->{'kill_at'} >= 5) {
					$r->{'killed'} = 1;
					signal_child($child, 'KILL');
				}
			}
		}
		sleep 0.05;
	}
	return;
}

# Signal a child and anything it started. The child joins its own process group
# in start_test, so a timeout also stops the servers a test spawned; if the
# group was never made, fall back to the one pid.
sub signal_child {
	my ($pid, $sig) = @_;
	my $sent = kill($sig, -$pid);
	kill($sig, $pid) unless $sent;
	return;
}

sub start_test {
	my ($test, $slot) = @_;
	my $display = $test;
	$display =~ s{^\Q$root\E/+}{};

	my ($fh, $tap) = tempfile('jawnos-tap-XXXXXX', TMPDIR => 1, UNLINK => 0);
	close $fh;

	my $pid = fork();
	die "run_tests_fork: fork: $!\n" unless defined $pid;

	if ($pid == 0) {
		# Its own process group, so a timeout stops the servers a test spawns as
		# well as the test itself. The parent sets the same group too; whichever
		# call lands first makes the group exist for the timeout kill.
		eval { POSIX::setpgid(0, 0) };
		# the child: all TAP goes to the temp file, never to our terminal
		# Drop our copies of the slot descriptors: the parent owns the lock, and
		# a test that leaks an fd must not hold a slot past its release.
		close($_) for grep { defined } @slot_fh;
		# A suite started from inside this test is nested; it must not pool.
		$ENV{'JAWNOS_IN_SUITE'} = 1;
		# Give the editor, manager and websocket the CPU first when the box is
		# busy; on an idle box this changes nothing. nice() only lowers priority
		# and never needs privilege; a platform without it just leaves this alone.
		eval { POSIX::nice($nice) } if $nice > 0;
		open(STDOUT, '>', $tap) or POSIX::_exit(127);
		open(STDERR, '>&', \*STDOUT) or POSIX::_exit(127);
		# Test::Builder finalises in END; an unflushed STDERR would be lost if
		# that path leaves through POSIX::_exit. TAP goes to STDOUT, so it needs the
		# same: a child that stopped through one of the guards above, or on a
		# handled signal, flushed nothing and the run reported a failure with no
		# assertion to read (that is how t/75 once failed with no 'not ok').
		select(STDERR); $| = 1; select(STDOUT); $| = 1;
		chdir $root or POSIX::_exit(127);

		# Each test gets its own copy of the house database; see JawnOSTest.
		if (!eval { JawnOSTest::isolate(); 1 }) {
			print STDERR "\n# run_tests_fork: database isolation failed: $@\n";
		}

		# FindBin was loaded for the runner; point it at this test before the
		# test's `use lib "$FindBin::Bin/lib"` compiles.
		$0 = $test;
		my $dir = dirname($test);
		$FindBin::Bin = $FindBin::RealBin = $dir;
		$FindBin::Script = $FindBin::RealScript = basename($test);

		# `do FILE` catches a runtime die into $@ instead of propagating it. A
		# caught require inside a module (IO::Compress::Zip probes optional
		# adapters) also lands there, so only report it when the test never got
		# as far as declaring a plan - that is the shape of a real die.
		$@ = '';
		do $test;
		my $err = $@;
		my $planned = 0;
		if (defined $Test::Builder::Test) {
			$planned = eval { $Test::Builder::Test->has_plan ? 1 : 0 };
		}
		if ($err && !$planned) {
			print STDERR "\n# run_tests_fork: $err\n";
			exit 3;
		}
		exit 0;
	}

	# Put the child in its own group from here too (the child does the same):
	# whichever call lands first makes the group exist for the timeout kill.
	eval { POSIX::setpgid($pid, $pid) };

	$running{$pid} = {
		test    => $test,
		display => $display,
		tap     => $tap,
		start   => time(),
		slot    => $slot,
	};
	return;
}

sub finish_test {
	my ($result, $status) = @_;
	release_slot($result->{'slot'});
	my $tap = slurp($result->{'tap'});
	unlink $result->{'tap'};

	my $elapsed = time() - $result->{'start'};
	my $exit    = $status >> 8;
	my $signal  = $status & 127;
	my $timed_out = $result->{'timed_out'} ? 1 : 0;
	my ($bail)  = $tap =~ /^Bail out!/m ? 1 : 0;
	# a TODO failure is an expected failure; an ok with TODO is an unexpected
	# success, which is a failure
	my $fails = 0;
	for my $line (split /\n/, $tap) {
		if ($line =~ /^not ok\b/) {
			$fails++ unless $line =~ /#\s*TODO\b/i;
		}
		elsif ($line =~ /^ok\b/ && $line =~ /#\s*TODO\b/i) {
			$fails++;
		}
	}
	my ($plan)  = $tap =~ /^1\.\.(\d+)/m;
	my $passing = defined $plan && !$fails && !$bail && !$signal && $exit == 0 && !$timed_out;

	$assertions += $plan if defined $plan;
	$durations{ $result->{'display'} } = $elapsed;

	print $tap if $verbose;
	printf "%-34s %s %6d ms\n", $result->{'display'},
		($passing ? 'ok' : ($timed_out ? 'TIMEOUT' : 'FAIL')), $elapsed * 1000
		unless $quiet && $passing;

	if ($passing) {
		push @passed, $result;
	}
	else {
		$result->{'tap'} = $tap;
		$result->{'exit'} = $exit;
		$result->{'signal'} = $signal;
		$result->{'timed_out'} = $timed_out;
		push @failed, $result;
	}
	return;
}

sub failure_excerpt {
	my ($result) = @_;
	my $tap = $result->{'tap'} // '';
	my $note = $result->{'timed_out'}
		? "  (timed out after $test_timeout s; the child was killed)\n" : '';
	my @lines = split /\n/, $tap;
	unless (@lines) {
		# Name how it ended, so the next silent death says which kind it was.
		my $exit   = $result->{'exit'}   // 0;
		my $signal = $result->{'signal'} // 0;
		return $note . "  (no output; the child exited $exit"
			. ($signal ? " on signal $signal" : '')
			. " before printing TAP)\n";
	}

	# the failing assertions and their diagnostics, plus the last lines that
	# explain a die or a missing plan
	my @out;
	for my $i (0 .. $#lines) {
		next unless $lines[$i] =~ /^not ok\b/ || $lines[$i] =~ /^#\s*Looks like/
			|| $lines[$i] =~ /^#\s*run_tests_fork:/;
		push @out, @lines[$i .. ($i + 3 > $#lines ? $#lines : $i + 3)];
	}
	@out = @lines[-20 .. $#lines] if !@out && @lines > 20;
	@out = @lines if !@out;
	@out = @out[0 .. 39] if @out > 40;
	return $note . join('', map { "  $_\n" } @out);
}

# --- duration hints ---------------------------------------------------------
# A scratch file, not repo state: it only decides the start order.

sub times_file {
	return $ENV{'JAWNOS_TEST_TIMES'} if defined $ENV{'JAWNOS_TEST_TIMES'};
	return "/tmp/jawnos-test-times-$<";
}

sub read_hints {
	open(my $fh, '<', times_file()) or return ();
	my %h;
	while (my $line = <$fh>) {
		chomp $line;
		next unless $line =~ /^(\d+(?:\.\d+)?)\t(.+)$/;
		$h{$2} = $1;
	}
	close $fh;
	return %h;
}

sub write_hints {
	my (%h) = @_;
	return unless %h;
	my %all = read_hints();          # keep the tests this run did not run
	$all{$_} = $h{$_} for keys %h;
	my $file = times_file();
	my $tmp  = "$file.$$";
	open(my $fh, '>', $tmp) or return;
	print $fh "$all{$_}\t$_\n" for sort keys %all;
	close $fh;
	rename($tmp, $file) or unlink $tmp;
	return;
}

# --- the shared slot pool ----------------------------------------------------

# Where the per-user pool lives. JAWNOS_TEST_SLOTS_DIR overrides it (the tests
# use this); otherwise the user runtime dir, then ~/.president, then /tmp. The
# uid suffix keeps a shared /tmp from mixing users.
sub test_slots_dir {
	return $ENV{'JAWNOS_TEST_SLOTS_DIR'}
		if defined $ENV{'JAWNOS_TEST_SLOTS_DIR'} && length $ENV{'JAWNOS_TEST_SLOTS_DIR'};
	my $base = defined $ENV{'XDG_RUNTIME_DIR'} && length $ENV{'XDG_RUNTIME_DIR'}
		? $ENV{'XDG_RUNTIME_DIR'}
		: defined $ENV{'HOME'} && length $ENV{'HOME'}
			? "$ENV{'HOME'}/.president"
			: File::Spec->tmpdir;
	return "$base/jawnos-test-slots-$<";
}

sub open_slot {
	my ($i, $dir) = @_;
	open(my $fh, '>>', "$dir/slot-$i") or return undef;
	$fh->autoflush(1);
	return $fh;
}

# The first slot that is free, or undef when another suite holds them all.
sub acquire_slot {
	for my $i (0 .. $#slot_fh) {
		return $i if $slot_fh[$i] && flock($slot_fh[$i], LOCK_EX | LOCK_NB);
	}
	return undef;
}

sub release_slot {
	my ($i) = @_;
	return unless defined $i && $slot_fh[$i];
	flock($slot_fh[$i], LOCK_UN);
	return;
}

sub slurp {
	my ($file) = @_;
	open(my $fh, '<', $file) or return '';
	local $/;
	my $text = <$fh>;
	close $fh;
	return defined $text ? $text : '';
}

# The short HEAD, or '' when nothing can be read. A tarball checkout, a missing
# git, or a broken repository must not stop the suite - and git's own "fatal:
# not a git repository" is not this run's news, so the probe is silent. The
# summary then says the tree is unknown instead of naming the wrong one.
sub head_commit {
	my $pid = open(my $fh, '-|');
	return '' unless defined $pid;
	if (!$pid) {
		open(STDERR, '>', File::Spec->devnull);
		exec('git', '-C', $root, 'rev-parse', '--short', 'HEAD')
			or POSIX::_exit(127);
	}
	my $out = <$fh>;
	close $fh;
	return '' unless defined $out && $out =~ /^([0-9a-f]{4,40})\s*$/;
	return $1;
}

sub cores {
	my @probes = (
		['nproc'],
		['getconf', '_NPROCESSORS_ONLN'],
		['sysctl', '-n', 'hw.ncpu'],
	);
	for my $probe (@probes) {
		open(my $fh, '-|', @$probe) or next;
		my $out = <$fh>;
		close $fh;
		next unless defined $out && $out =~ /^\s*(\d+)\s*$/;
		return $1 if $1 > 0;
	}
	return undef;
}

sub usage {
	print <<'USAGE';
Usage: perl scripts/run_tests_fork.pl [options] [test files or directories...]

  --jobs N   run N test files at once (clamped to the core count by
             scripts/run_tests.pl; this script honours what it is given)
  --slots N  the shared pool's capacity (default min(8, cores))
  --no-pool  run without the shared pool (a nested or single-purpose run)
  --nice N   lower test children's priority by N (default 10; 0 disables)
  --test-timeout N  kill a test that runs past N seconds (default 600;
             0 or --no-test-timeout disables) and report it as TIMEOUT
  --serial   run one file at a time
  --nightly  include `# suite: nightly` tests when expanding a directory
  -v         print each test's TAP
  --quiet    only print failures

With no paths this runs every non-nightly t/*.t. A file named explicitly runs
even when it is nightly. A test marked `# suite: exclusive` runs after the
parallel phase, one at a time. The app environment is booted once and forked
per test; scripts/run_tests.pl is the front door. A prove switch the fork
engine does not recognise falls back to prove.
USAGE
}

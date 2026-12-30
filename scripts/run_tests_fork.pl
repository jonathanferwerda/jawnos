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
#   perl scripts/run_tests_fork.pl                 every t/*.t, the box's test capacity at once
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
# process group and is killed after --test-timeout seconds and reported as
# TIMEOUT, so the suite fails fast instead of blocking. Without an explicit
# --test-timeout, --no-test-timeout or JAWNOS_TEST_TIMEOUT, the limit is per
# test: ten times its recorded duration, clamped to 120..1800 s, or 600 s for a
# test the hints do not know. --print-timeout <test> prints that number.
# The whole run has its own wall-clock cap: --suite-timeout N (or
# JAWNOS_SUITE_TIMEOUT) kills every child at N seconds and fails the run with
# `Result: FAIL (suite timeout)`. A landing run (role land) defaults to 600 s;
# iterate runs have no cap unless one is set. --print-suite-timeout prints it.
#
# `--slots N` (or JAWNOS_TEST_SLOTS) bounds how many test children every suite
# on the box runs at once. Each child holds its slot(s) for its whole life, and
# the slots live in one per-user directory, so two agents iterating at the same
# time share the box's test capacity instead of each starting that many. The
# capacity comes from scripts/test_budget.pl: the core count minus a slice the
# house keeps, so a bigger box runs more and a small one still leaves room. A
# suite started from inside a test (t/43 runs this runner) sees JAWNOS_IN_SUITE
# and skips the pool, so nested runs cannot deadlock on slots the outer suite is
# holding. `--no-pool` turns it off.
#
# The lander and an iterating agent share that pool with different rights.
# `--role land|iterate` (or JAWNOS_TEST_ROLE, default iterate) and `--reserve N`
# (or JAWNOS_TEST_RESERVE, default a third of the capacity) keep R slots
# (`R = min(reserve, capacity - 1)`) that only the lander may lock, so an agent
# holding every iterate slot still cannot starve a landing suite.
#
# The gate lease makes that yield dynamic. Before its suite runs, the lander
# writes a lease (TestBudget::gate_write()) naming its job count. An iterate
# runner outside a suite reads it and starts no new child beyond
# `capacity - jobs` while the lease is live and its pid alive: children already
# running finish, but new starts leave the box to the gate, so a landing wave
# begins on a stable box instead of three agents saturating it at once. A lease
# older than JAWNOS_GATE_LEASE_MAX (default 3600 s) or whose pid is gone is
# ignored, so a killed coordinator cannot wedge iterate work.
#
# A test may ask for more than one slot with `# suite: slots N` in its first 40
# lines; the request is clamped to the pool, and the child holds all N for its
# whole life (or runs unweighted without a pool). `# suite: exclusive` means all
# the slots its role may lock, so a landing exclusive test really is alone while
# an iterate one still yields the lander's reserve.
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
use JSON::PP ();
use POSIX ();
use Time::HiRes qw(time sleep);

require "$FindBin::Bin/test_budget.pl";
require "$FindBin::Bin/process_ledger.pl" if -f "$FindBin::Bin/process_ledger.pl";

# Record each test child we start so orphan_reaper.pl can stop it if this
# runner dies without cleaning up. A child's start time and command line go in
# the same record, so a reused pid is never signalled by mistake. The ledger
# is best-effort: a read-only or removed ledger directory changes nothing.
sub ledger_record {
	# A nested run (JAWNOS_IN_SUITE) skips the pool too, and must not create the
	# shared slot directory just to leave a record beside it: a test that pins
	# "a nested run never touches the pool" depends on that directory staying
	# absent (t/43-test-runner.t).
	return if $ENV{'JAWNOS_IN_SUITE'};
	my ($pid, $kind) = @_;
	return unless defined &ProcessLedger::record;
	eval { ProcessLedger::record(pid => $pid, kind => $kind, owner => $$) };
	return;
}

sub ledger_forget {
	my ($pid) = @_;
	return unless defined &ProcessLedger::remove;
	eval { ProcessLedger::remove($pid) };
	return;
}

my $root = abs_path("$FindBin::Bin/..");
die "run_tests_fork: cannot find the repo root\n"
	unless defined $root && -f "$root/perl/subroutines.pl";
chdir $root or die "run_tests_fork: chdir $root: $!\n";
$ENV{JAWNOS_ROOT} = $root;

# A pre-push hook exports GIT_DIR (and friends) to the suite. Every test that
# builds a throwaway git repo would inherit it, and `git -C <temp>` would act on
# this checkout. Start every run with the git environment cleared.
delete @ENV{qw(GIT_DIR GIT_WORK_TREE GIT_INDEX_FILE GIT_OBJECT_DIRECTORY GIT_COMMON_DIR)};

# The fork engine may be started directly (a landing unit, a pre-push hook) with
# the service manager's minimal PATH; the tests need the dev toolchain
# (cargo, java/Android, node, go, cmake, ninja) and local::lib on the
# environment. Seed it before any test child starts.
{
	my $toolchain = "$FindBin::Bin/../lib/JawnOS/Platform/Toolchain.pm";
	if (-f $toolchain && eval { require $toolchain; 1 }) {
		JawnOS::Platform::Toolchain::augment_env(\%ENV);
	}
}

# The box auto-updates: a git watcher pulls and restarts the app, sometimes while
# a suite is mid-flight. One run that began on one commit and ended on another
# still prints one summary, and that summary is then credited to whichever
# commit happened to be HEAD. Stamp the tree here, stamp it again once the last
# child is reaped, and say so when the two disagree.
my $head_before = head_commit();

my ($jobs, $serial, $verbose, $quiet, $nightly, $slots, $no_pool, $nice,
	$role_opt, $reserve_opt, $print_timeout, $print_slots, $test_timeout_given,
	$suite_timeout, $print_suite_timeout);
# A per-test wall-clock limit. 600 s is several times the slowest test on a
# loaded box, so a legitimate run never reaches it; it is the backstop that turns
# a hung child into a failure instead of a suite that never returns. An explicit
# value (flag or environment) is an absolute override; otherwise the limit is
# computed per test from its duration hint.
my $test_timeout = (defined $ENV{'JAWNOS_TEST_TIMEOUT'} && $ENV{'JAWNOS_TEST_TIMEOUT'} =~ /^\d+$/)
	? $ENV{'JAWNOS_TEST_TIMEOUT'} : 600;
$test_timeout_given = 1
	if defined $ENV{'JAWNOS_TEST_TIMEOUT'} && $ENV{'JAWNOS_TEST_TIMEOUT'} =~ /^\d+$/;
GetOptions(
	'jobs=s'        => \$jobs,
	'slots=s'       => \$slots,
	'nice=s'        => \$nice,
	'role=s'        => \$role_opt,
	'reserve=s'     => \$reserve_opt,
	'print-timeout=s' => \$print_timeout,
	'print-suite-timeout' => \$print_suite_timeout,
	'print-slots=s' => \$print_slots,
	'test-timeout=s' => sub { $test_timeout = $_[1]; $test_timeout_given = 1 },
	'no-test-timeout' => sub { $test_timeout = 0; $test_timeout_given = 1 },
	'suite-timeout=s' => sub { $suite_timeout = $_[1] },
	'no-suite-timeout' => sub { $suite_timeout = 0 },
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
if (defined $role_opt && $role_opt !~ /^(?:land|iterate)$/) {
	print STDERR "run_tests_fork: --role needs land or iterate\n";
	exit 2;
}
my $role = defined $role_opt ? $role_opt
	: (defined $ENV{'JAWNOS_TEST_ROLE'} && length $ENV{'JAWNOS_TEST_ROLE'})
		? $ENV{'JAWNOS_TEST_ROLE'} : 'iterate';
if ($role !~ /^(?:land|iterate)$/) {
	print STDERR "run_tests_fork: JAWNOS_TEST_ROLE needs land or iterate\n";
	exit 2;
}

# The whole-run wall-clock cap: a landing wave that has not finished its suite
# within ten minutes is stuck (the landing suite's p99 is well under six), so
# the land role gets a 600 s default. Iterate runs have no suite cap unless one
# is asked for; their per-test limit is the backstop. JAWNOS_SUITE_TIMEOUT or
# --suite-timeout overrides either way, and 0 disables.
if (!defined $suite_timeout) {
	if (defined $ENV{'JAWNOS_SUITE_TIMEOUT'} && length $ENV{'JAWNOS_SUITE_TIMEOUT'}) {
		$suite_timeout = $ENV{'JAWNOS_SUITE_TIMEOUT'};
	}
	else {
		$suite_timeout = $role eq 'land' ? 600 : 0;
	}
}
if ($suite_timeout !~ /^\d+$/) {
	print STDERR "run_tests_fork: --suite-timeout needs a number of seconds (0 disables)\n";
	exit 2;
}
if (defined $reserve_opt && $reserve_opt !~ /^\d+$/) {
	print STDERR "run_tests_fork: --reserve needs a number of slots\n";
	exit 2;
}
my $reserve;
if (defined $reserve_opt) {
	$reserve = $reserve_opt;
}
elsif (defined $ENV{'JAWNOS_TEST_RESERVE'} && length $ENV{'JAWNOS_TEST_RESERVE'}) {
	if ($ENV{'JAWNOS_TEST_RESERVE'} !~ /^\d+$/) {
		print STDERR "run_tests_fork: JAWNOS_TEST_RESERVE needs a number of slots\n";
		exit 2;
	}
	$reserve = $ENV{'JAWNOS_TEST_RESERVE'};
}

# --- the budget and the pool's capacity --------------------------------------
# TestBudget owns the arithmetic (scripts/test_budget.pl): capacity is the core
# count minus a slice the house keeps, and the lander's reserve is a share of
# that capacity. The lander keeps R slots that only it may lock, so an agent
# holding every iterate slot still leaves room for a landing wave. R is capped
# at capacity - 1, which leaves at least one slot for iterate work.
my $capacity = defined $slots ? $slots
	: (defined $ENV{'JAWNOS_TEST_SLOTS'}
		&& $ENV{'JAWNOS_TEST_SLOTS'} =~ /^\d+$/
		&& $ENV{'JAWNOS_TEST_SLOTS'} > 0)
		? $ENV{'JAWNOS_TEST_SLOTS'}
		: TestBudget::capacity();
$capacity = 1 if $capacity < 1;

$reserve = TestBudget::reserve($capacity) unless defined $reserve;
my $reserved = $reserve < $capacity - 1 ? $reserve : $capacity - 1;
$reserved = 0 if $reserved < 0;
my $allowed_count = ($role eq 'iterate') ? $capacity - $reserved : $capacity;
$allowed_count = 1 if $allowed_count < 1;

$serial = 1 if defined $jobs && $jobs == 1;
$jobs = TestBudget::capacity() unless defined $jobs;
$jobs = $capacity if $jobs > $capacity;
$jobs = 1 if $serial;
$jobs = 1 if $jobs < 1;

# --- small observable helpers -----------------------------------------------
# These print one number and exit before the pool, the boot, or any test runs.
# t/43 uses them to pin the timeout and slot arithmetic without a timed run.
if (defined $print_timeout) {
	my $display = display_name($print_timeout);
	my %h = read_hints();
	my $seconds = $test_timeout_given
		? $test_timeout
		: per_test_timeout($h{$display});
	print "$seconds\n";
	exit 0;
}
if (defined $print_suite_timeout) {
	print "$suite_timeout\n";
	exit 0;
}
if (defined $print_slots) {
	print test_slot_need($print_slots), "\n";
	exit 0;
}

# --- the shared slot pool ----------------------------------------------------
# One per-user pool of slots, shared by every suite on the box. A child holds a
# slot (or several, if its header asks) for its whole test, so a scoped run
# still interleaves with a full suite as that suite's children finish. The
# default capacity is the box's test budget (TestBudget::capacity()), so a lone
# run uses what it can; only overlapping runs share it. flock drops a
# slot when its holder dies, so a killed runner cannot leak one. A nested run (a
# test starting this runner) sees JAWNOS_IN_SUITE set by the child below and does
# not pool; role and reserve are then no-ops.
my (@slot_fh, %held_slot, $pool_dir, $pool_capacity, $pool_on);
if (!$no_pool && !$ENV{'JAWNOS_IN_SUITE'}) {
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
my $limit = ($pool_on && $allowed_count < $jobs) ? $allowed_count : $jobs;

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
my $suite_deadline = $suite_timeout > 0 ? $started + $suite_timeout : 0;
my $suite_timed_out = 0;
my @not_run;
my (%running, @failed, @passed, %durations);
my $progress_done = 0;

# Each child is its own process group so a timeout can stop what it spawned;
# that also takes it out of the terminal's foreground group, so a Ctrl-C must be
# forwarded or the runner would exit and leave the tests running.
$SIG{'INT'} = $SIG{'TERM'} = sub {
	signal_child($_, 'TERM') for keys %running;
	exit 1;
};
# A normal exit or a die inside this runner leaves no live test records
# behind; a hard kill cannot run this and leaves them for orphan_reaper.pl.
# Only the runner itself forgets: a forked test child inherits %running with
# its siblings' pids and must not remove their records.
my $runner_pid = $$;
END {
	if ($$ == $runner_pid) {
		ledger_forget($_) for keys %running;
	}
}
my $assertions = 0;

progress_write();
run_batch($limit, @parallel);
if (@exclusive && !$suite_timed_out) {
	# An exclusive test needs the whole pool. Raise the gate lease to the full
	# capacity first: under the lander's normal lease (capacity - jobs) an
	# iterate runner may still start children and hold the slots this phase
	# waits for, and the landing suite timed out there (ticket 00005372).
	# jobs = capacity stops new iterate starts; their running children drain
	# and the exclusive test runs. When the lease belongs to this run's own
	# lander it keeps that pid and the lander still clears it.
	my $exclusive_lease_owned = 0;
	if ($pool_on && !$ENV{'JAWNOS_IN_SUITE'}) {
		$exclusive_lease_owned = 1 if eval { TestBudget::gate_claim_all($capacity) };
	}
	run_batch(1, @exclusive) if !$suite_timed_out;
	TestBudget::gate_clear($$) if $exclusive_lease_owned;
}

my $wall = time() - $started;
write_hints(%durations);

# --- say it ------------------------------------------------------------------

# The second stamp, taken before anything is printed so the warning cannot lag
# the numbers it is about.
my $head_after = head_commit();

if ($suite_timed_out) {
	my $not_run_note = '';
	if (@not_run) {
		my @show = @not_run > 5 ? @not_run[0 .. 4] : @not_run;
		$not_run_note = ', ' . scalar(@not_run) . ' not run: '
			. join(' ', map { display_name($_) } @show);
		$not_run_note .= ' ...' if @not_run > 5;
	}
	print "\nrun_tests_fork: suite timed out after ${suite_timeout} s; "
		. (@failed ? scalar(@failed) . ' running test(s) killed' : 'no test finished')
		. "$not_run_note\n";
}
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
print $suite_timed_out ? "Result: FAIL (suite timeout)\n"
              : @failed ? "Result: FAIL (" . scalar(@failed) . " test file(s))\n"
              : "Result: PASS\n";

# A moved HEAD is a warning, not a failure: the tests that ran did pass. It is
# the attribution that is wrong, and only the person reading can decide what the
# result is worth, so both trees are named.
if (length $head_before && length $head_after && $head_after ne $head_before) {
	print STDERR "\nrun_tests_fork: WARNING: HEAD moved during this run: $head_before -> $head_after\n",
		"run_tests_fork: WARNING: these results span two trees; do not attribute them to either commit alone.\n";
}

exit( (@failed || $suite_timed_out) ? 1 : 0 );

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

# A test declares it must run in a clean perl interpreter (not the COW
# app-preloaded fork child) with `# suite: fresh-perl` in its first 40 lines.
# start_test execs a fresh $^X for it; timeout, slots, pgrp and TAP capture
# stay with the fork supervisor.
sub is_fresh_perl {
	my ($file) = @_;
	open(my $fh, '<', $file) or return 0;
	my $line_no = 0;
	while (defined(my $line = <$fh>)) {
		return 1 if $line =~ /^\s*#\s*suite:\s*fresh-perl\b/;
		last if ++$line_no >= 40;
	}
	return 0;
}

# A test may ask for several slots with `# suite: slots N` in its first 40
# lines. N is clamped to the pool capacity; it is the number of distinct slot
# files the child holds for its whole life.
sub parse_slots {
	my ($file) = @_;
	open(my $fh, '<', $file) or return 1;
	my $line_no = 0;
	while (defined(my $line = <$fh>)) {
		return $1 if $line =~ /^\s*#\s*suite:\s*slots\s+(\d+)\b/;
		last if ++$line_no >= 40;
	}
	return 1;
}

# How many slots a run of this file asks for. An exclusive test means the whole
# pool, so a landing exclusive test is really alone; the pool clamps the request
# to the role's allowed slots when it acquires them.
sub test_slot_need {
	my ($file) = @_;
	return $capacity if is_exclusive($file);
	my $n = parse_slots($file);
	$n = $capacity if $n > $capacity;
	$n = 1 if $n < 1;
	return $n;
}

# Ten times a test's recorded duration, clamped to 120..1800 s, or 600 s when
# the hints do not know it. This is the per-test limit when no absolute
# override was given; a landing run's suite-timeout cap (600 s by default) is
# the tighter backstop on the whole run.
sub per_test_timeout {
	my ($hint) = @_;
	return 600 unless defined $hint && $hint =~ /^\d+(?:\.\d+)?$/ && $hint > 0;
	my $seconds = int(10 * $hint);
	$seconds = 120  if $seconds < 120;
	$seconds = 1800 if $seconds > 1800;
	return $seconds;
}

# Drain one batch. The file-scoped %running is the whole run's child table, so a
# batch is finished only when its queue and every child are gone.
sub run_batch {
	my ($limit, @batch) = @_;
	my @queue = @batch;
	while (@queue || keys %running) {
		# The whole-run deadline is checked before starting anything and in
		# the wait below, so a suite stuck on a slow child or on slot
		# acquisition (an exclusive test waiting for the whole pool) fails
		# at the cap instead of blocking forever.
		if ($suite_deadline && !$suite_timed_out && time() >= $suite_deadline) {
			$suite_timed_out = 1;
			my $now = time();
			for my $child (sort keys %running) {
				my $r = $running{$child};
				$r->{'suite_timed_out'} = 1;
				$r->{'timed_out'}      = 1;
				$r->{'kill_at'}        = $now;
				signal_child($child, 'TERM');
			}
			push @not_run, @queue;
			@queue = ();
		}
		my $gate_blocked = 0;
		while (@queue && keys(%running) < $limit) {
			my $slots = $pool_on ? acquire_slots(test_slot_need($queue[0])) : undef;
			if ($pool_on && !defined $slots) {
				$gate_blocked = 1
					if $role eq 'iterate' && !$ENV{'JAWNOS_IN_SUITE'} && TestBudget::gate_active();
				last;
			}
			start_test(shift @queue, $slots);
		}

		# No child of ours is running but tests remain: every slot is held by another
		# suite, or the gate lease has capped us below what it is holding. Give it a
		# moment and try again instead of spinning. While a landing gate is active,
		# wait longer: the lease is not going anywhere, and a hot spin only burns the
		# box the gate is trying to keep stable.
		if (!keys %running) {
			next if $suite_timed_out && !@queue;
			sleep($gate_blocked ? 0.2 : 0.05);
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

		# Nothing finished. Kill any child past its own limit; escalate to KILL
		# after a short grace so it can flush TAP and exit on its own.
		my $now = time();
		for my $child (sort keys %running) {
			my $r = $running{$child};
			next unless ($r->{'timeout'} // 0) > 0;
			if (!$r->{'timed_out'} && $now - $r->{'start'} >= $r->{'timeout'}) {
				$r->{'timed_out'} = 1;
				$r->{'kill_at'}   = $now;
				signal_child($child, 'TERM');
			}
			elsif ($r->{'timed_out'} && !$r->{'killed'} && $now - $r->{'kill_at'} >= 5) {
				$r->{'killed'} = 1;
				signal_child($child, 'KILL');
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

sub display_name {
	my ($test) = @_;
	my $display = $test;
	$display =~ s{^\Q$root\E/+}{};
	return $display;
}

sub start_test {
	my ($test, $slots) = @_;
	my $display = display_name($test);
	my $timeout = $test_timeout_given ? $test_timeout : per_test_timeout($hint{$display});

	my ($fh, $tap) = tempfile('jawnos-tap-XXXXXX', TMPDIR => 1, UNLINK => 0);
	close $fh;

	my $pid = fork();
	die "run_tests_fork: fork: $!\n" unless defined $pid;

	if ($pid == 0) {
		# Its own process group, so a timeout stops the servers a test spawns as
		# well as the test itself. The parent sets the same group too; whichever
		# call lands first makes the group exist for the timeout kill.
		eval { POSIX::setpgid(0, 0) };
		# The runner's INT/TERM handler closes over %running (the sibling pids
		# alive when this child was forked). A test that forks a helper and later
		# sends it TERM (or a timeout) would run that inherited handler and
		# broadcast TERM to its siblings. Reset it, then install the harness's
		# own scratch cleanup handler, which only touches this pid's dirs.
		$SIG{$_} = 'DEFAULT' for qw(INT TERM HUP);
		eval { JawnOSTest::_install_scratch_signals() };
		# the child: all TAP goes to the temp file, never to our terminal
		# Drop our copies of the slot descriptors: the parent owns the lock, and
		# a test that leaks an fd must not hold a slot past its release.
		close($_) for grep { defined } @slot_fh;
		# A suite started from inside this test is nested; it must not pool,
		# and it must never overwrite the outer run's progress file.
		$ENV{'JAWNOS_IN_SUITE'} = 1;
		delete $ENV{'JAWNOS_TEST_PROGRESS_FILE'};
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

		# A test marked `# suite: fresh-perl` cannot run in this COW app-loaded
		# child (inherited Loader/AUTOLOAD + flock/app state); exec a clean perl
		# with the same captured fds, pgrp, timeout and slot accounting.
		if (is_fresh_perl($test)) {
			exec($^X, '-Ilib', $test)
				or do { warn "run_tests_fork: fresh-perl exec failed for $test: $!"; POSIX::_exit(127); };
		}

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
	ledger_record($pid, 'test');

	$running{$pid} = {
		pid     => $pid,
		test    => $test,
		display => $display,
		tap     => $tap,
		start   => time(),
		timeout => $timeout,
		slots   => $slots,
	};
	return;
}

sub finish_test {
	my ($result, $status) = @_;
	ledger_forget($result->{'pid'}) if defined $result->{'pid'};
	release_slots($result->{'slots'});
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
	$progress_done++;
	progress_write();
	return;
}

# Write the running test count where the landing coordinator can read it while
# the suite runs. The coordinator names the path; an ordinary run has none.
sub progress_write {
	my $path = $ENV{'JAWNOS_TEST_PROGRESS_FILE'};
	return unless defined $path && length $path;
	my $tmp = "$path.$$.tmp";
	open(my $fh, '>', $tmp) or return;
	print $fh JSON::PP->new->canonical->encode({
		done  => $progress_done,
		total => scalar(@tests),
	}), "\n";
	close $fh;
	rename($tmp, $path) or unlink $tmp;
	return;
}

sub failure_excerpt {
	my ($result) = @_;
	my $tap = $result->{'tap'} // '';
	my $note = $result->{'suite_timed_out'}
		? "  (killed by the suite timeout at $suite_timeout s)\n"
		: $result->{'timed_out'}
			? "  (timed out after " . ($result->{'timeout'} // $test_timeout) . " s; the child was killed)\n"
			: '';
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

# Where the per-user pool lives. TestBudget::slots_dir() owns the path (it is
# also where the gate lease is written); the name stays for the call sites and
# the tests.
sub test_slots_dir {
	return TestBudget::slots_dir();
}

sub open_slot {
	my ($i, $dir) = @_;
	open(my $fh, '>>', "$dir/slot-$i") or return undef;
	$fh->autoflush(1);
	return $fh;
}

# Acquire N distinct slots from the first allowed index, or all of them or
# nothing: a child that needs four slots must not start with three. The request
# is clamped to the role's allowed slots, so an iterate test that asks for more
# than it may lock still runs instead of waiting forever. Any slot already taken
# releases the ones this call acquired and the caller retries after a child ends.
#
# %held_slot tracks what this runner holds: flock on a descriptor this process
# already locked succeeds again, so without it two children of one runner would
# be handed the same slot.
sub acquire_slots {
	my ($n) = @_;
	# A live gate lease caps an iterate runner outside a suite to capacity minus
	# the lander's jobs (never above its role's allowance). Zero means wait: the
	# caller sleeps and retries once a running child ends. A land runner, or a
	# nested suite, ignores the lease.
	my $allowed = $allowed_count;
	if ($role eq 'iterate' && !$ENV{'JAWNOS_IN_SUITE'}) {
		my $lease = TestBudget::gate_active();
		# The exclusive phase's own lease (written by this runner) must not
		# cap the runner that raised it to the whole pool; an ancestor's land
		# lease still does.
		if ($lease && $lease->{'pid'} != $$) {
			my $cap = $capacity - $lease->{'jobs'};
			$cap = 0 if $cap < 0;
			$cap = $allowed if $cap > $allowed;
			$allowed = $cap;
		}
	}
	return undef if $allowed <= 0;
	$n = $allowed if !defined $n || $n > $allowed;
	$n = 1 if $n < 1;
	my @got;
	for my $i (0 .. $allowed - 1) {
		next if $held_slot{$i};
		next unless $slot_fh[$i];
		if (flock($slot_fh[$i], LOCK_EX | LOCK_NB)) {
			$held_slot{$i} = 1;
			push @got, $i;
			return \@got if @got == $n;
		}
	}
	release_slots(\@got) if @got;
	return undef;
}

sub release_slots {
	my ($slots) = @_;
	return unless $slots;
	for my $i (@$slots) {
		next unless defined $i && $slot_fh[$i];
		flock($slot_fh[$i], LOCK_UN);
		delete $held_slot{$i};
	}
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

sub usage {
	print <<'USAGE';
Usage: perl scripts/run_tests_fork.pl [options] [test files or directories...]

  --jobs N   run N test files at once (clamped to the test capacity, which
             defaults to TestBudget::capacity())
  --slots N  the shared pool's capacity (default the box's test capacity)
  --role R   land or iterate (default JAWNOS_TEST_ROLE, else iterate)
  --reserve N  slots only the lander may lock (default a third of the capacity)
  --no-pool  run without the shared pool (a nested or single-purpose run)
  --nice N   lower test children's priority by N (default 10; 0 disables)
  --test-timeout N  kill a test that runs past N seconds (0 disables) and
             report it as TIMEOUT; without an override the limit is ten times
             the test's recorded duration, clamped to 120..1800 s, or 600 s
  --suite-timeout N  cap the whole run at N seconds (0 disables); a timed-out
             run kills its children and reports Result: FAIL (suite timeout).
             Default 600 s for the land role, no cap for iterate, overridden
             by JAWNOS_SUITE_TIMEOUT.
  --print-timeout TEST  print the computed timeout for TEST and exit
  --print-suite-timeout  print the resolved suite timeout and exit
  --print-slots TEST    print the parsed slot count for TEST and exit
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

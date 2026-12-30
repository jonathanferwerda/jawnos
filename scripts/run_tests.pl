#!/usr/bin/perl

# Run the t/ regression suite in parallel.
#
#   perl scripts/run_tests.pl                  every test, the box's test capacity of jobs
#   perl scripts/run_tests.pl -v t/01-names.t  one file, verbose
#   perl scripts/run_tests.pl --jobs 4         a specific job count
#   perl scripts/run_tests.pl --serial         one file at a time
#   perl scripts/run_tests.pl --prove          the old prove path
#   perl scripts/run_tests.pl --nightly        include `# suite: nightly` tests
#   perl scripts/run_tests.pl --slots 6        the shared pool's capacity
#   perl scripts/run_tests.pl --role land      claim the lander's reserved slots
#   perl scripts/run_tests.pl --reserve 2      slots only the lander may lock
#   perl scripts/run_tests.pl --no-pool        run without the shared pool
#   perl scripts/run_tests.pl --nice 15        run tests below the house
#   perl scripts/run_tests.pl --dry-run        print the command, run nothing
#
# Before any suite run - every tier (gate, land, release, --nightly), the
# pre-push path and an explicit test-file run - the runner first runs
# `scripts/guide_test.pl --strict` against this tree. A write action in the
# app registry with neither a verify clause nor an accepted reason fails the
# gate before a test starts: the report is printed and a line names the
# uncovered write(s) and scripts/guide_test.pl / scripts/guide_test_accepted.json.
# A clean report is captured so the gate stays quiet. `--help` and `--dry-run`
# skip the preflight, and a tree without scripts/guide_test.pl (a fixture or
# partial checkout) carries on without it.
#
# A test whose first 40 lines carry `# suite: nightly` is not part of the
# landing gate: a bare run and a directory target skip it, --nightly includes
# it, and naming the file explicitly runs it either way. The nightly suite
# (qa/run.pl --profile full) passes --nightly.
#
# The engine is scripts/run_tests_fork.pl: it boots subroutines.pl once and
# forks one child per test file, instead of starting a fresh Perl and re-loading
# the app for every file (prove's way). The tests are unchanged - each still
# gets its own process and temp sandbox - and the TAP is parsed the same way.
#
# A prove switch the fork engine does not know (--timer, --failures, -Q, ...)
# falls back to prove automatically, as does --prove.
#
# All suites on the box draw from one shared pool of slots, so two agents
# iterating at once share the box's test capacity instead of each starting that
# many. The capacity comes from scripts/test_budget.pl: the core count minus a
# slice the house keeps, so a bigger box runs more and a small one still leaves
# room. A lone run is unchanged; `--slots N` sizes the pool, `--no-pool` turns
# it off, and a nested run (a test starting this script) bypasses it. Test
# children run at nice 10 by default so the editor and the app win on a busy
# box; `--nice 0` restores the caller's priority. A test marked
# `# suite: exclusive` runs after the parallel phase, one at a time, for a
# timing test that cannot wait on its condition.
#
# A landing suite claims reserved slots so an agent already holding every
# iterate slot cannot starve it: `--role land|iterate` (or JAWNOS_TEST_ROLE,
# default iterate) and `--reserve N` (or JAWNOS_TEST_RESERVE, default a third of
# the capacity) are forwarded to the engine. `--role` and `--reserve` reach the
# command line only when given here; the environment alone is inherited.
# See scripts/run_tests_fork.pl and docs/AGENTS-concurrency.md.
#
# Measured on the 12-core house box: the whole suite is ~12-20s with the fork
# engine. `prove -l t` is serial (~46s) and `prove -l -j8 t` is ~15s on an idle
# box; either way, never run bare `prove -l t` when iterating.
#
# The pre-push hook calls this script.

use strict;
use warnings;

use Cwd qw(abs_path);
use FindBin ();
use IPC::Open3 qw(open3);
use Symbol qw(gensym);

require "$FindBin::Bin/test_budget.pl";

# where.pl records every lookup in the live ledger; a test run must not. The one
# test that checks the row turns this off for itself and uses a fixture database.
$ENV{'JAWNOS_WHERE_LOG_OFF'} = 1;

# A pre-push hook exports GIT_DIR (and friends) to the suite. Every test that
# builds a throwaway git repo would inherit it, and `git -C <temp>` would act on
# this checkout. Start every run with the git environment cleared.
delete @ENV{qw(GIT_DIR GIT_WORK_TREE GIT_INDEX_FILE GIT_OBJECT_DIRECTORY GIT_COMMON_DIR)};

# A landing unit, a pre-push hook or an agent shell may start the suite with the
# service manager's minimal PATH and no local::lib; the tests (cargo, engine
# builds, Android, local::lib modules) need the dev toolchain. Seed it once so
# the fork engine and every test child inherit it.
{
	my $toolchain = "$FindBin::Bin/../lib/JawnOS/Platform/Toolchain.pm";
	if (-f $toolchain && eval { require $toolchain; 1 }) {
		JawnOS::Platform::Toolchain::augment_env(\%ENV);
	}
}

my ($jobs, $serial, $dry, $jobs_given, $prove, $nightly, $slots, $slots_given, $no_pool, $nice, $nice_given, $test_timeout, $test_timeout_given, $suite_timeout, $suite_timeout_given, $role, $role_given, $reserve, $reserve_given);
my @pass;
while (@ARGV) {
	my $arg = shift @ARGV;
	if    ($arg eq '--serial')  { $serial = 1 }
	elsif ($arg eq '--dry-run') { $dry = 1 }
	elsif ($arg eq '--prove')   { $prove = 1 }
	elsif ($arg eq '--nightly') { $nightly = 1 }
	elsif ($arg eq '--no-pool') { $no_pool = 1 }
	elsif ($arg eq '--help')    { print_usage(); exit 0 }
	elsif ($arg eq '--jobs')    { $jobs_given = 1; $jobs = shift @ARGV }
	elsif ($arg =~ /^--jobs=(.*)$/) { $jobs_given = 1; $jobs = $1 }
	elsif ($arg eq '--slots')   { $slots_given = 1; $slots = shift @ARGV }
	elsif ($arg =~ /^--slots=(.*)$/) { $slots_given = 1; $slots = $1 }
	elsif ($arg eq '--role')    { $role_given = 1; $role = shift @ARGV }
	elsif ($arg =~ /^--role=(.*)$/) { $role_given = 1; $role = $1 }
	elsif ($arg eq '--reserve') { $reserve_given = 1; $reserve = shift @ARGV }
	elsif ($arg =~ /^--reserve=(.*)$/) { $reserve_given = 1; $reserve = $1 }
	elsif ($arg eq '--nice')    { $nice_given = 1; $nice = shift @ARGV }
	elsif ($arg =~ /^--nice=(.*)$/) { $nice_given = 1; $nice = $1 }
	elsif ($arg eq '--test-timeout') { $test_timeout_given = 1; $test_timeout = shift @ARGV }
	elsif ($arg =~ /^--test-timeout=(.*)$/) { $test_timeout_given = 1; $test_timeout = $1 }
	elsif ($arg eq '--no-test-timeout') { $test_timeout_given = 1; $test_timeout = 0 }
	elsif ($arg eq '--suite-timeout') { $suite_timeout_given = 1; $suite_timeout = shift @ARGV }
	elsif ($arg =~ /^--suite-timeout=(.*)$/) { $suite_timeout_given = 1; $suite_timeout = $1 }
	elsif ($arg eq '--no-suite-timeout') { $suite_timeout_given = 1; $suite_timeout = 0 }
	else                        { push @pass, $arg }
}
if ($slots_given) {
	die "run_tests: --slots needs a positive number\n"
		unless defined $slots && $slots =~ /^\d+$/ && $slots > 0;
}
if ($role_given) {
	die "run_tests: --role needs land or iterate\n"
		unless defined $role && $role =~ /^(?:land|iterate)$/;
}
elsif (defined $ENV{'JAWNOS_TEST_ROLE'} && length $ENV{'JAWNOS_TEST_ROLE'}) {
	die "run_tests: JAWNOS_TEST_ROLE needs land or iterate\n"
		unless $ENV{'JAWNOS_TEST_ROLE'} =~ /^(?:land|iterate)$/;
	$role = $ENV{'JAWNOS_TEST_ROLE'};
}
if ($reserve_given) {
	die "run_tests: --reserve needs a number of slots\n"
		unless defined $reserve && $reserve =~ /^\d+$/;
}
elsif (defined $ENV{'JAWNOS_TEST_RESERVE'} && length $ENV{'JAWNOS_TEST_RESERVE'}) {
	die "run_tests: JAWNOS_TEST_RESERVE needs a number of slots\n"
		unless $ENV{'JAWNOS_TEST_RESERVE'} =~ /^\d+$/;
	$reserve = $ENV{'JAWNOS_TEST_RESERVE'};
}
if ($nice_given) {
	die "run_tests: --nice needs a number from 0 to 20\n"
		unless defined $nice && $nice =~ /^\d+$/ && $nice <= 20;
}
if ($test_timeout_given) {
	die "run_tests: --test-timeout needs a number of seconds (0 disables)\n"
		unless defined $test_timeout && $test_timeout =~ /^\d+$/;
}
if ($suite_timeout_given) {
	die "run_tests: --suite-timeout needs a number of seconds (0 disables)\n"
		unless defined $suite_timeout && $suite_timeout =~ /^\d+$/;
}
if ($jobs_given) {
	die "run_tests: --jobs needs a positive number\n" unless defined $jobs && $jobs =~ /^\d+$/ && $jobs > 0;
	my $capacity = TestBudget::capacity();
	$jobs = $capacity if $jobs > $capacity;
}
if (!$jobs_given) {
	$jobs = TestBudget::capacity();
}
$serial = 1 if $jobs == 1;

# The fork engine understands -v/--verbose/--quiet; anything else is prove's.
my @switches = grep { /^-/ } @pass;
my @unknown  = grep { !($_ eq '-v' || $_ eq '--verbose' || $_ eq '--quiet') } @switches;
my @targets  = grep { !/^-/ } @pass;
my $engine   = ($prove || @unknown) ? 'prove' : 'fork';

my @cmd;
if ($engine eq 'fork') {
	@cmd = ($^X, 'scripts/run_tests_fork.pl');
	push @cmd, $serial ? '--serial' : ('--jobs', $jobs);
	push @cmd, '--slots', $slots if defined $slots;
	push @cmd, '--role', $role if $role_given;
	push @cmd, '--reserve', $reserve if $reserve_given && defined $reserve;
	push @cmd, '--nice', $nice if defined $nice;
	push @cmd, '--test-timeout', $test_timeout if $test_timeout_given;
	push @cmd, '--suite-timeout', $suite_timeout if $suite_timeout_given;
	push @cmd, '--no-pool' if $no_pool;
	push @cmd, grep { $_ eq '--quiet' } @switches;
	push @cmd, '-v' if grep { $_ eq '-v' || $_ eq '--verbose' } @switches;
	push @cmd, '--nightly' if $nightly;
	push @cmd, @targets ? @targets : 't';
}
else {
	@cmd = ('prove', '-l');
	push @cmd, ('-j', $jobs) unless $serial;
	push @cmd, @switches;
	# prove has no nightly switch, so expand directory targets here the way the
	# fork engine does: a directory loses its `# suite: nightly` files unless
	# --nightly is given, while a file named explicitly always runs. This is the
	# "filter" choice for the fallback; without it prove would run a directory
	# wholesale and the landing gate would pick up the hardware gates.
	push @cmd, prove_targets($nightly, @targets);
	if ($suite_timeout_given && $suite_timeout > 0) {
		@cmd = ('timeout', '-k', '10', $suite_timeout, @cmd);
	}
}

if ($dry) {
	print join(' ', @cmd), "\n";
	exit 0;
}

# Guide write-verification gate: a write action with no verify clause and no
# accepted reason in scripts/guide_test_accepted.json fails the landing gate
# before a test starts. Run it in this script's own tree, not the caller's cwd;
# guide_test.pl finds its registry and allowlist relative to its own path. It is
# absent in a stripped or fixture tree, so that carries on.
my $root = abs_path("$FindBin::Bin/..");
if (my $guide_rc = guide_preflight($root)) {
	exit $guide_rc;
}

# A linked worktree has no config.json and no database file - both are install
# local and gitignored - and the app reads the config at load, so without them
# every test file fails and the landing reads as a broken change. Seed them
# first; a no-op in the primary checkout, and never a tracked write. Rationale:
# docs/AGENTS-concurrency.md.
if (-f "$FindBin::Bin/worktree_seed.pl") {
	system($^X, "$FindBin::Bin/worktree_seed.pl");
}

exec @cmd;
die "run_tests: cannot run @cmd: $!\n";

sub guide_preflight {
	my ($root) = @_;
	my $guide = "$root/scripts/guide_test.pl";
	return 0 unless -f $guide;
	my $err = gensym;
	my $pid = open3(my $in, my $out, $err, $^X, $guide, '--strict');
	close $in;
	local $/;
	my $stdout = <$out>;
	my $stderr = <$err>;
	$stdout = '' unless defined $stdout;
	$stderr = '' unless defined $stderr;
	close $out;
	close $err;
	waitpid($pid, 0);
	my $code = $? >> 8;
	return 0 if $code == 0;
	my $report = $stdout . $stderr;
	print $report if length $report;
	my (@uncovered, $in_section);
	for my $line (split /\n/, $stdout) {
		if ($line =~ /^Uncovered writes/) { $in_section = 1; next }
		if ($in_section) {
			if ($line =~ /^\s+(\S+)\s*$/) { push @uncovered, $1 }
			elsif ($line =~ /^\S/) { $in_section = 0 }
		}
	}
	if (@uncovered) {
		print STDERR "run_tests: guide_test --strict failed: uncovered write(s) "
			. join(', ', @uncovered)
			. " - add a verify clause or an accepted reason in\n"
			. "  scripts/guide_test_accepted.json (see scripts/guide_test.pl), then rerun.\n";
	}
	else {
		print STDERR "run_tests: guide_test --strict failed (exit $code) - see scripts/guide_test.pl"
			. " and scripts/guide_test_accepted.json, then rerun.\n";
	}
	return $code || 1;
}

sub print_usage {
	print <<'USAGE';
Usage: perl scripts/run_tests.pl [options] [test files or prove switches...]

  --jobs N   run N test files at once (clamped to the test capacity)
  --serial   run one file at a time
  --slots N  the shared pool's capacity (default the box's test capacity)
  --role R   land or iterate (default JAWNOS_TEST_ROLE, else iterate)
  --reserve N  slots only the lander may lock (default a third of the capacity)
  --no-pool  run without the shared pool (a nested or single-purpose run)
  --nice N   lower test children's priority by N (default 10; 0 disables)
  --test-timeout N  kill a test past N seconds (default 600; 0 disables)
  --suite-timeout N  cap the whole suite at N seconds (default: 600 for the
             land role, none for iterate; 0 disables). JAWNOS_SUITE_TIMEOUT
             overrides it.
  --prove    use prove instead of the forking engine
  --nightly  include `# suite: nightly` tests (skipped by default)
  --dry-run  print the command and exit (skips the guide preflight)
  --help     show this message

Before running tests (including an explicit test file), the runner runs
scripts/guide_test.pl --strict: an uncovered or unaccepted app write fails the
gate before any test starts. A missing guide_test.pl is tolerated.

With no paths this runs the whole non-nightly suite with the box's test
capacity of jobs (scripts/test_budget.pl: cores minus a slice for the house).
All suites on the box share one pool of slots, so overlapping runs wait for
each other instead of each starting that many children. A lone run is
unchanged, and its children run at nice 10 so the house wins on a busy box. A test marked `# suite: nightly` runs when the file is named
explicitly. A prove switch the fork engine does not recognise falls back to
prove.
USAGE
}

# prove knows no nightly marker, so the fallback expands a directory target
# itself: keep its plain tests unless --nightly was given, but never drop a file
# the caller named. The fork engine does the same in-process.
sub prove_targets {
	my ($include_nightly, @targets) = @_;
	my @out;
	for my $target (@targets ? @targets : ('t')) {
		if (-d $target) {
			push @out, grep { $include_nightly || !is_nightly_file($_) }
				sort glob("$target/*.t");
		}
		else {
			push @out, $target;
		}
	}
	return @out;
}

sub is_nightly_file {
	my ($file) = @_;
	open(my $fh, '<', $file) or return 0;
	my $line_no = 0;
	while (defined(my $line = <$fh>)) {
		return 1 if $line =~ /^\s*#\s*suite:\s*nightly\b/;
		last if ++$line_no >= 40;
	}
	return 0;
}

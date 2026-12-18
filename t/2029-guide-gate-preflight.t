# tests-for: scripts/run_tests.pl
# covers:    the guide_test --strict preflight in the suite runner: a failing
#            uncovered write aborts before the suite and names the action,
#            --help and --dry-run skip it, a clean run stays quiet and
#            continues, and a missing guide_test.pl is tolerated. Uses a
#            fixture tree with a stub guide_test.pl and a stub engine so the
#            real suite, database and network are never touched.

use strict;
use warnings;
use utf8;

use Cwd qw(abs_path getcwd);
use File::Copy qw(copy);
use File::Path qw(make_path);
use File::Temp qw(tempdir);
use FindBin;
use IPC::Open3 qw(open3);
use Symbol qw(gensym);
use Test::More;

my $root = abs_path("$FindBin::Bin/..");
my $runner = "$root/scripts/run_tests.pl";
my $budget = "$root/scripts/test_budget.pl";
my $guide = "$root/scripts/guide_test.pl";

sub write_text {
	my ($path, $text) = @_;
	open(my $fh, '>', $path) or die "$path: $!";
	print $fh $text;
	close $fh;
}

sub read_text {
	my ($path) = @_;
	open(my $fh, '<', $path) or die "$path: $!";
	local $/;
	my $text = <$fh>;
	close $fh;
	return $text;
}

# run_tests.pl reads scripts/test_budget.pl at load, then its preflight runs
# <tree>/scripts/guide_test.pl from the runner's own path and execs
# scripts/run_tests_fork.pl for a suite. A fixture tree needs only those two
# stubs beside a copy of the runner and the budget module.
sub fixture {
	my (%opt) = @_;
	my $dir = tempdir(CLEANUP => 1);
	make_path("$dir/scripts");
	write_text("$dir/scripts/run_tests.pl", read_text($runner));
	copy($budget, "$dir/scripts/test_budget.pl") or die "copy budget: $!";

	my $marker = "$dir/suite-ran";
	write_text("$dir/scripts/run_tests_fork.pl", <<"PL");
#!/usr/bin/perl
open(my \$fh, '>', '$marker') or die \$!;
print \$fh "ran\\n";
close \$fh;
exit 0;
PL
	chmod 0755, "$dir/scripts/run_tests_fork.pl" or die "chmod: $!";

	if (defined $opt{guide}) {
		write_text("$dir/scripts/guide_test.pl", $opt{guide});
	}
	return ($dir, $marker);
}

sub run_runner {
	my ($dir, @args) = @_;
	my $cwd = getcwd();
	chdir $dir or die "chdir $dir: $!";
	my $err = gensym;
	my $pid = open3(my $in, my $out, $err, $^X, "$dir/scripts/run_tests.pl", @args);
	close $in;
	chdir $cwd or die "chdir back: $!";
	local $/;
	my $stdout = <$out>;
	my $stderr = <$err>;
	$stdout = '' unless defined $stdout;
	$stderr = '' unless defined $stderr;
	close $out;
	close $err;
	waitpid($pid, 0);
	return ($? >> 8, $stdout, $stderr, $stdout . $stderr);
}

# A stub that prints a human report with one uncovered write and exits 1, the
# shape guide_test.pl --strict has on a failure.
my $failing_guide = <<'PL';
#!/usr/bin/perl
print "Guide write verification coverage (read-only)\n";
print "covered: 1  accepted: 0  uncovered: 1\n";
print "\nUncovered writes (no verify spec and not accepted):\n";
print "  demo/new_write\n";
print STDERR "guide_test: stub failure\n";
exit 1;
PL

# 1. A failing strict preflight aborts before the suite, prints the report and
#    names the uncovered write plus the script and allowlist.
{
	my ($dir, $marker) = fixture(guide => $failing_guide);
	my ($rc, $stdout, $stderr, $all) = run_runner($dir);
	isnt($rc, 0, 'a failing guide preflight fails the run');
	ok(!-e $marker, 'the suite never starts when the preflight fails');
	like($all, qr/Guide write verification coverage/, 'the preflight report is printed');
	like($all, qr/demo\/new_write/, 'the failing output names the uncovered write');
	like($stderr, qr/guide_test --strict failed/, 'a clear failure line is printed');
	like($stderr, qr/demo\/new_write/, 'the failure line names the uncovered write');
	like($stderr, qr/scripts\/guide_test\.pl/, 'the failure line points at guide_test.pl');
	like($stderr, qr/scripts\/guide_test_accepted\.json/, 'the failure line points at the allowlist');
}

# 2. An explicit single-file target still runs the preflight (documented
#    behavior): the gate refuses before the named test can run.
{
	my ($dir, $marker) = fixture(guide => $failing_guide);
	my ($rc, $stdout, $stderr, $all) = run_runner($dir, 't/foo.t');
	isnt($rc, 0, 'an explicit test target still runs the preflight');
	ok(!-e $marker, 'and the named test never starts when it fails');
	like($all, qr/demo\/new_write/, 'and the uncovered write is named');
}

# 3. --help exits 0 without running the preflight.
{
	my ($dir, $marker) = fixture(guide => $failing_guide);
	my ($rc, $stdout, $stderr, $all) = run_runner($dir, '--help');
	is($rc, 0, '--help exits 0 even with a failing guide_test.pl');
	like($stdout, qr/Usage: perl scripts\/run_tests\.pl/, '--help prints usage');
	unlike($all, qr/demo\/new_write/, '--help does not run the preflight');
	ok(!-e $marker, '--help runs no suite');
}

# 4. --dry-run prints the suite command and exits 0 without running the
#    preflight or the suite.
{
	my ($dir, $marker) = fixture(guide => $failing_guide);
	my ($rc, $stdout, $stderr, $all) = run_runner($dir, '--dry-run');
	is($rc, 0, '--dry-run exits 0 even with a failing guide_test.pl');
	like($stdout, qr/run_tests_fork\.pl .* t\n/, '--dry-run prints the suite command');
	unlike($all, qr/demo\/new_write/, '--dry-run does not run the preflight');
	ok(!-e $marker, '--dry-run runs no suite');
}

# 5. A clean preflight is quiet and the suite runs.
{
	my $noisy_pass = <<'PL';
#!/usr/bin/perl
print "Guide write verification coverage (read-only)\n";
print "All writes are covered or accepted.\n";
exit 0;
PL
	my ($dir, $marker) = fixture(guide => $noisy_pass);
	my ($rc, $stdout, $stderr, $all) = run_runner($dir);
	is($rc, 0, 'a clean preflight lets the suite run and exit 0');
	ok(-e $marker, 'the suite ran after the clean preflight');
	unlike($all, qr/Guide write verification coverage/,
		'the clean preflight report is not printed to the gate output');
	unlike($all, qr/guide_test --strict failed/, 'no failure line on a clean run');
}

# 6. A tree with no scripts/guide_test.pl (a stripped or fixture checkout) is
#    tolerated and the suite runs.
{
	my ($dir, $marker) = fixture();
	ok(!-e "$dir/scripts/guide_test.pl", 'the fixture has no guide_test.pl');
	my ($rc, $stdout, $stderr, $all) = run_runner($dir);
	is($rc, 0, 'a missing guide_test.pl does not fail the run');
	ok(-e $marker, 'the suite still runs when guide_test.pl is absent');
	unlike($all, qr/guide_test/, 'nothing is printed about a missing preflight');
}

# 7. A report error (exit 2) also aborts and does not pretend to name an
#    uncovered write.
{
	my $error_guide = <<'PL';
#!/usr/bin/perl
print STDERR "guide_test: error: accepted entry 'demo/x' has no reason\n";
exit 2;
PL
	my ($dir, $marker) = fixture(guide => $error_guide);
	my ($rc, $stdout, $stderr, $all) = run_runner($dir);
	is($rc, 2, 'a guide_test report error propagates its non-zero exit');
	ok(!-e $marker, 'and the suite never starts');
	like($all, qr/has no reason/, 'the report error is printed');
	like($stderr, qr/guide_test --strict failed \(exit 2\)/,
		'the failure line reports the exit status');
	like($stderr, qr/scripts\/guide_test_accepted\.json/, 'and points at the allowlist');
}

# 8. The shipped tree's guide_test.pl --strict passes today, so the real gate
#    is not red (the test never asserts the coverage counts).
{
	my $err = gensym;
	my $pid = open3(my $in, my $out, $err, $^X, $guide, '--strict');
	close $in;
	local $/;
	my $stdout = <$out> // '';
	my $stderr = <$err> // '';
	close $out;
	close $err;
	waitpid($pid, 0);
	is($? >> 8, 0, 'the shipped guide_test.pl --strict passes the current tree')
		or diag("$stdout$stderr");
}

done_testing();

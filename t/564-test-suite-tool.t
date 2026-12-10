# tests-for: scripts/tools/test-suite.sh
# covers:    the test-suite shelf tool - the picker for a dirty tree, the full
#            suite for a clean one, and the --full/--nightly/--files/--jobs/
#            --serial/--quiet/--dry-run switches it hands to the runners

use strict;
use warnings;

use FindBin;
use lib "$FindBin::Bin/lib", "t/lib";
use Test::More;
use RepoSource;

my $root = repo_root();
my $tool = "$root/scripts/tools/test-suite.sh";

ok(-f $tool, 'the test-suite tool is on the shelf')
	or BAIL_OUT("missing $tool");

# The dry run is the deterministic face of the tool: it prints the command it
# would run and touches nothing. Every mode below fixes that command exactly.
sub dry_run {
	my @args = @_;
	open(my $fh, '-|', 'sh', $tool, '--dry-run', @args)
		or die "test-suite: cannot run $tool: $!";
	my $out = do { local $/; <$fh> };
	close $fh;
	my $rc = $? >> 8;
	return ($rc, defined $out ? $out : '');
}

my ($rc, $out) = dry_run('--full');
is($rc, 0, '--full dry run exits 0');
like($out, qr{^perl scripts/run_tests\.pl$}m,
	'--full prints the full runner command');
unlike($out, qr/--nightly/, '--full does not ask for the nightly set');

($rc, $out) = dry_run('--nightly');
is($rc, 0, '--nightly dry run exits 0');
like($out, qr{^perl scripts/run_tests\.pl --nightly$}m,
	'--nightly adds the nightly switch');

($rc, $out) = dry_run('--files', 'lib/Foo.pm');
is($rc, 0, '--files dry run exits 0');
like($out, qr{^perl scripts/tests_for\.pl --files lib/Foo\.pm --run$}m,
	'--files asks the picker about exactly those paths');

($rc, $out) = dry_run('--full', '--jobs', '1', '--serial', '--quiet');
is($rc, 0, 'runner switches dry run exits 0');
like($out, qr{^perl scripts/run_tests\.pl --jobs 1 --serial --quiet$}m,
	'--jobs/--serial/--quiet pass through to the runner in one stable order');

($rc, $out) = dry_run('--full', '--jobs=2');
is($rc, 0, '--jobs=N dry run exits 0');
like($out, qr{^perl scripts/run_tests\.pl --jobs 2$}m,
	'--jobs=N is accepted and forwarded');

($rc, $out) = dry_run('--files', 'lib/Foo.pm', '--jobs', '2');
is($rc, 0, '--files with runner switches dry run exits 0');
like($out, qr{^perl scripts/tests_for\.pl --files lib/Foo\.pm --json --gate$}m,
	'the jobs path asks the picker for the gate selection it will run');
like($out, qr{^then: perl scripts/run_tests\.pl --jobs 2 <selected tests>$}m,
	'and hands that selection to the runner with the switches');

($rc, $out) = dry_run('--full', '--files', 'lib/Foo.pm');
is($rc, 2, 'two modes at once are refused');

done_testing();

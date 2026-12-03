# tests-for: qa/guide_learn_python_bench.py docs/guide-learn-python.md
# covers:    The Python Guide-learning benchmark. Its standard-library self-test
#           validates the chronological split formula (42/18 from 60),
#           leave-one-out folds, accuracy/macro-F1/coverage, the majority
#           baseline and the feature text, without importing numpy or sklearn.
#           When the system python3 also has numpy + scikit-learn, the full
#           benchmark runs on a fixture generated from the Perl benchmark and
#           writes a JSON report with both splits and the requested models. The
#           /tmp venv is never required; the full path skips when the tools are
#           absent.

use strict;
use warnings;

use FindBin;
use lib "$FindBin::Bin/lib", "t/lib";
use Test::More;
use File::Temp qw(tempdir);
use JSON::PP ();

my $root   = "$FindBin::Bin/..";
my $script = "$root/qa/guide_learn_python_bench.py";
ok(-f $script, 'the Python benchmark script exists');

sub shquote {
	my ($s) = @_;
	$s =~ s/'/'\\''/g;
	return "'$s'";
}

# Run a command and return (combined output, exit code).
sub run_capture {
	my (@argv) = @_;
	my $cmd = join(' ', map { shquote($_) } @argv) . ' 2>&1';
	my $out = `$cmd`;
	return ($out, $? >> 8);
}

# Find a Python 3 on PATH. The benchmark's self-test needs only the stdlib.
my $py;
for my $cand ( 'python3', 'python' ) {
	my $rc = system("$cand -c 'import sys' >/dev/null 2>&1");
	if ($rc == 0) { $py = $cand; last }
}
plan skip_all => 'python3 is not available' unless $py;

# --------------------------------------------------------------- self-test
my ($out, $rc) = run_capture($py, $script, '--self-test');
is($rc, 0, 'the standard-library self-test exits 0');
like($out, qr/all \d+ self-test checks passed/, 'the self-test reports every check passed');
unlike($out, qr/^FAIL /m, 'no self-test check fails');
like($out, qr/42 train/, 'the self-test pins the 42-row chronological train split');
like($out, qr/macro-F1 = 4\/9/, 'the self-test pins the macro-F1 formula');
like($out, qr/majority baseline/, 'the self-test covers the majority baseline');

# ---------------------------------------------------- full benchmark (optional)
my $ml = system("$py -c 'import numpy, sklearn' >/dev/null 2>&1") == 0;
SKIP: {
	skip 'system python3 lacks numpy and scikit-learn', 9 unless $ml;

	# Generate the fixture from the Perl benchmark so the /tmp file is not
	# required. The full benchmark is bounded so a slow box cannot hang the suite.
	my $dir = tempdir( CLEANUP => 1 );
	require "$root/scripts/guide_learn_bench.pl";
	my $fixture = "$dir/fixture.json";
	open( my $fh, '>', $fixture ) or die "write $fixture: $!";
	print {$fh} JSON::PP->new->canonical->encode( guide_learn_fixture_rows() );
	close $fh;

	my $json = "$dir/report.json";
	my @cmd  = ( $py, $script, '--fixture', $fixture, '--json', $json,
		'--no-embeddings' );
	my ($bout, $brc);
	if ( system('sh', '-c', 'command -v timeout >/dev/null 2>&1') == 0 ) {
		( $bout, $brc ) = run_capture( 'timeout', '300', @cmd );
	}
	else {
		( $bout, $brc ) = run_capture(@cmd);
	}
	is( $brc, 0, 'the full benchmark exits 0' );
	ok( -f $json, 'the full benchmark writes a JSON report' );
	my $raw = -f $json
		? do { local $/; open( my $rfh, '<', $json ) or die $!; <$rfh> }
		: '';
	my $report = eval { JSON::PP->new->decode($raw) } || {};
	is( $report->{'rows'}, 60, 'the report covers the sixty-row fixture' );
	my @modes = sort keys %{ $report->{'splits'} || {} };
	is_deeply( \@modes, [ 'chronological', 'leave-one-out' ], 'both splits are scored' );
	my $models = $report->{'splits'}{'chronological'}{'models'} || {};
	ok( exists $models->{'TF-IDF + LogReg'}, 'TF-IDF + logistic regression is scored' );
	ok( exists $models->{'TF-IDF + kNN(k=3, cosine)'}, 'TF-IDF + kNN is scored' );
	ok( exists $models->{'TF-IDF -> LSA(20) + LogReg'}, 'the LSA pipeline is scored' );
	ok( exists $models->{'TF-IDF -> MLP(64)'}, 'the MLP is scored' );
	ok( exists $models->{'majority baseline'}, 'the majority baseline is scored' );
}

done_testing();

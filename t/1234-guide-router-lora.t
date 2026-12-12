# tests-for: qa/guide_router_lora_bench.py docs/guide-router-lora.md
# covers:    The Guide action-router LoRA experiment harness. Its standard-
#           library self-test validates the fixture guard, the 42/18
#           chronological split, the router prompt and target, JSON action
#           parsing (bare, fenced and in prose, with abstention on no JSON), the
#           accuracy/macro-F1/coverage metrics, the majority baseline, the
#           deterministic hashed perceptron port and the ledger success
#           predicate. The --plan mode prints the GPU recipe without importing
#           torch. The stdlib baseline on a fixture generated from the Perl
#           benchmark reproduces the Perl perceptron row (77.8% accuracy,
#           macro-F1 0.767) and writes a JSON report; the LoRA path is absent
#           unless --lora is asked for.

use strict;
use warnings;

use FindBin;
use lib "$FindBin::Bin/lib", "t/lib";
use Test::More;
use File::Temp qw(tempdir);
use JSON::PP ();

my $root   = "$FindBin::Bin/..";
my $script = "$root/qa/guide_router_lora_bench.py";
my $doc    = "$root/docs/guide-router-lora.md";
ok(-f $script, 'the router experiment script exists');
ok(-f $doc, 'the router experiment doc exists');

sub shquote {
	my ($s) = @_;
	$s =~ s/'/'\\''/g;
	return "'$s'";
}

sub run_capture {
	my (@argv) = @_;
	my $cmd = join(' ', map { shquote($_) } @argv) . ' 2>&1';
	my $out = `$cmd`;
	return ($out, $? >> 8);
}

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
like($out, qr/macro-F1/, 'the self-test covers macro-F1');
like($out, qr/ledger query keeps only proven turns/, 'the self-test covers the ledger predicate');

# --------------------------------------------------------------- plan mode
my ($plan, $prc) = run_capture($py, $script, '--plan');
is($prc, 0, '--plan prints the GPU recipe and exits 0');
like($plan, qr/LoRA/, 'the plan names LoRA');
like($plan, qr/Guardrails/, 'the plan states the guardrails');
like($plan, qr/closed action vocabulary/i, 'the plan keeps the closed vocabulary');

# --------------------------------------------- baseline on the Perl fixture
{
	my $dir = tempdir( CLEANUP => 1 );
	require "$root/scripts/guide_learn_bench.pl";
	my $fixture = "$dir/fixture.json";
	open( my $fh, '>', $fixture ) or die "write $fixture: $!";
	print {$fh} JSON::PP->new->canonical->encode( guide_learn_fixture_rows() );
	close $fh;

	my @cmd = ( $py, $script, '--fixture', $fixture, '--json', "$dir/report.json" );
	my ($bout, $brc);
	if ( system('sh', '-c', 'command -v timeout >/dev/null 2>&1') == 0 ) {
		( $bout, $brc ) = run_capture( 'timeout', '120', @cmd );
	}
	else {
		( $bout, $brc ) = run_capture(@cmd);
	}
	is($brc, 0, 'the stdlib baseline runs on the fixture');
	like($bout, qr/rows: 60\s+train: 42\s+test: 18/, 'the fixture splits 42/18');
	like($bout, qr/perceptron\s+77\.8%/, 'the perceptron port reproduces the Perl row');

	my $raw = do { local $/; open( my $rfh, '<', "$dir/report.json" ) or die $!; <$rfh> };
	my $report = eval { JSON::PP->new->decode($raw) } || {};
	my $p = $report->{'perceptron'} || {};
	ok(abs(($p->{'accuracy'} // 0) - 0.7778) < 0.001, 'the report pins 77.8% accuracy');
	ok(abs(($p->{'macro_f1'} // 0) - 0.767) < 0.01, 'the report pins macro-F1 0.767');
	is($p->{'coverage'}, 1, 'the perceptron always answers');
	ok(!exists $report->{'lora'}, 'the LoRA path is absent unless asked for');
}

done_testing();

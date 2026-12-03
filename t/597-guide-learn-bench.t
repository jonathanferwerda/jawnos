# tests-for: scripts/guide_learn_bench.pl
# covers:    The read-only Guide learn benchmark. The embedded fixture is sixty
#           labelled turns over ten actions; tokenising mirrors the Guide's
#           stop list; the baseline is a faithful local copy of
#           guide_turn_action_hint's overlap-plus-topic/app scoring and abstains
#           below its thresholds; the hashed multi-class perceptron is
#           deterministic for a fixed seed and learns a money paraphrase; a run
#           returns accuracy, macro-F1, latency, model size, per-action counts
#           and the chronological or leave-one-out split; the pure-Perl dense
#           matrix carries the same linear model; PDL status is a defined answer
#           even when PDL is absent. No database and no PDL are required.

use strict;
use warnings;

use FindBin;
use lib "$FindBin::Bin/lib", "t/lib";
use Test::More;

my $root = "$FindBin::Bin/..";
require "$root/scripts/guide_learn_bench.pl";

# --------------------------------------------------------------- fixture data
my $rows = guide_learn_fixture_rows();
is(scalar(@{$rows}), 60, 'the fixture has sixty labelled turns');
my %count;
$count{ $_->{'action'} }++ foreach @{$rows};
is(scalar(keys %count), 10, 'ten actions');
is_deeply([ sort values %count ], [ (6) x 10 ], 'six paraphrases per action');
is_deeply([ sort keys %count ], [ sort qw(money agenda recall measure records person find weather play_music open_app) ],
	'the fixture names the house actions');

# --------------------------------------------------------------- tokenisation
is_deeply(guide_learn_tokens('How much MONEY do I have?'), [ 'much', 'money' ],
	'lowercase, punctuation and stop words dropped');
is_deeply(guide_learn_tokens(''), [], 'an empty question has no tokens');
is(guide_learn_hash('w:money'), guide_learn_hash('w:money'),
	'feature hashing is stable within a process');

# ---------------------------------------------------- baseline weighted memory
my $memory = [
	{ question => 'how much money do i have available', topic => 'budget',
		window_app => 'accounting', action => 'money' },
	{ question => 'what is on my calendar today', topic => 'appointments',
		window_app => 'clock', action => 'agenda' },
];
my $hit = guide_learn_baseline_predict(
	{ question => 'how much money do i have', topic => 'budget' }, $memory);
is($hit->{'action'}, 'money', 'a similar question names the money action');
ok($hit->{'confident'}, 'a clear winner is confident');
my $miss = guide_learn_baseline_predict(
	{ question => 'what is the weather tonight' }, $memory);
is($miss->{'action'}, undef, 'a question with no overlap abstains');
ok(!$miss->{'confident'}, 'an abstention is not confident');

# ------------------------------------------------------------- perceptron
my $m1 = guide_learn_train_perceptron($rows, dim => 512, epochs => 4, seed => 7);
my $m2 = guide_learn_train_perceptron($rows, dim => 512, epochs => 4, seed => 7);
is($m1->{'nonzero'}, $m2->{'nonzero'}, 'a fixed seed gives the same model size');
my $probe = { question => 'how much money is available', topic => 'budget',
	window_app => 'accounting' };
is(guide_learn_predict_perceptron($m1, $probe),
	guide_learn_predict_perceptron($m2, $probe),
	'a fixed seed gives the same prediction');
is(guide_learn_predict_perceptron($m1, $probe), 'money',
	'a money paraphrase predicts money');
ok($m1->{'nonzero'} > 0, 'the model has non-zero weights');
is($m1->{'size_bytes'}, $m1->{'nonzero'} * 8, 'model size is derived from the weights');

# --------------------------------------------------------------- report shape
my $report = guide_learn_run($rows,
	split => 0.7, epochs => 6, dim => 512, matrix_dim => 256, seed => 12345);
is($report->{'rows'}, 60, 'the report counts every turn');
is($report->{'train_size'} + $report->{'test_size'}, 60,
	'the chronological split covers every turn');
is($report->{'mode'}, 'chronological', 'the default split is chronological');
foreach my $name (qw(baseline perceptron matrix)) {
	my $m = $report->{$name};
	ok(defined $m, "$name has a result row");
	ok($m->{'accuracy'} >= 0 && $m->{'accuracy'} <= 1, "$name accuracy is a ratio");
	ok($m->{'macro_f1'} >= 0 && $m->{'macro_f1'} <= 1, "$name macro-F1 is a ratio");
	ok($m->{'latency_us'} >= 0, "$name latency is non-negative");
}
ok($report->{'baseline'}{'coverage'} >= 0 && $report->{'baseline'}{'coverage'} <= 1,
	'baseline coverage is a ratio');
like($report->{'perceptron'}{'model_size'}, qr/weights/, 'the perceptron reports its weights');
like($report->{'matrix'}{'model_size'}, qr/floats/, 'the matrix reports its floats');
is($report->{'matrix'}{'dim'}, 256, 'the matrix uses the requested width');
my $sum = 0;
$sum += $_ foreach values %{ $report->{'per_action'} };
is($sum, 60, 'per-action counts sum to the turns');

# --------------------------------------------------------------- leave-one-out
my $loo = guide_learn_run($rows,
	loo => 1, epochs => 4, dim => 512, matrix_dim => 128, seed => 1);
is($loo->{'mode'}, 'leave-one-out', 'LOO mode is reported');
is($loo->{'test_size'}, 60, 'LOO holds out every turn once');
is($loo->{'predictions'}, 60, 'LOO makes one prediction per turn');
ok($loo->{'perceptron'}{'accuracy'} >= 0 && $loo->{'perceptron'}{'accuracy'} <= 1,
	'LOO perceptron accuracy is a ratio');

# -------------------------------------------------------------------- PDL
my $available = guide_learn_pdl_load();
ok(defined $available, 'PDL status is defined even when PDL is absent');
ok(guide_learn_usage() =~ /read-only/, 'the usage text says the benchmark is read-only');

done_testing();

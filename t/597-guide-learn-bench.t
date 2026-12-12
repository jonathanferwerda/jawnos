# tests-for: scripts/guide_learn_bench.pl
# covers:    The read-only Guide learn benchmark. The embedded fixture is sixty
#           labelled turns over ten actions; tokenising mirrors the Guide's
#           stop list; the baseline is a faithful local copy of
#           guide_turn_action_hint's overlap-plus-topic/app scoring and abstains
#           below its thresholds; the hashed multi-class perceptron is
#           deterministic for a fixed seed and learns a money paraphrase; a run
#           returns accuracy, macro-F1, latency, model size, per-action counts
#           and the chronological or leave-one-out split; the pure-Perl dense
#           matrix carries the same linear model; the multinomial logistic
#           regression is deterministic, learns a money paraphrase and reports
#           the same fields; --features rich adds character 3-5 grams and the
#           topic x app interaction while both plain and rich variants are
#           scored; PDL status is a defined answer even when PDL is absent. The
#           live loader keeps a verified turn as a labelled success while
#           unverified, a verified thumbs-down and a failed outcome stay out. No
#           house database and no PDL are required (the selection test builds a
#           throwaway SQLite table).

use strict;
use warnings;

use FindBin;
use lib "$FindBin::Bin/lib", "t/lib";
use Test::More;
use DBI;
use File::Temp qw(tempdir);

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

# ------------------------------------------------------------- feature modes
my $feature_row = { question => 'how much money do i have', topic => 'budget',
	window_app => 'accounting' };
my %plain_features = map { $_ => 1 } @{ guide_learn_features($feature_row) };
ok(!grep({ /^c[345]:/ } keys %plain_features),
	'the plain feature set carries no character grams');
is_deeply(guide_learn_features($feature_row),
	guide_learn_features($feature_row, 'plain'),
	'plain is the default feature mode');
my %rich_features = map { $_ => 1 } @{ guide_learn_features($feature_row, 'rich') };
ok(exists $rich_features{'tx:budget:accounting'},
	'the rich feature set carries the topic x app interaction');
ok((grep { /^c3:/ } keys %rich_features), 'the rich feature set carries 3-grams');
ok((grep { /^c5:/ } keys %rich_features), 'the rich feature set carries 5-grams');
ok(!exists $rich_features{'tx:budget:'},
	'a missing window app contributes no interaction');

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
is($m1->{'features'}, 'plain', 'the perceptron defaults to the plain feature set');
my $mrich = guide_learn_train_perceptron($rows, dim => 512, epochs => 4,
	seed => 7, features => 'rich');
is($mrich->{'features'}, 'rich', 'the perceptron accepts the rich feature set');
ok($mrich->{'nonzero'} > $m1->{'nonzero'},
	'the rich perceptron has more non-zero weights than the plain one');

# ------------------------------------------------------- logistic regression
my $l1 = guide_learn_train_logistic($rows, dim => 512, logistic_epochs => 30, seed => 7);
my $l2 = guide_learn_train_logistic($rows, dim => 512, logistic_epochs => 30, seed => 7);
is($l1->{'kind'}, 'logistic', 'the logistic model names itself');
is($l1->{'nonzero'}, $l2->{'nonzero'}, 'a fixed seed gives the same logistic model size');
is($l1->{'size_bytes'}, $l1->{'nonzero'} * 8,
	'the logistic model size is derived from its weights');
is(guide_learn_predict_logistic($l1, $probe),
	guide_learn_predict_logistic($l2, $probe),
	'a fixed seed gives the same logistic prediction');
is(guide_learn_predict_logistic($l1, $probe), 'money',
	'the logistic model learns a money paraphrase');
ok($l1->{'nonzero'} > 0, 'the logistic model has non-zero weights');

# --------------------------------------------------------------- report shape
my $report = guide_learn_run($rows,
	split => 0.7, epochs => 6, dim => 512, matrix_dim => 256, seed => 12345,
	logistic_dim => 512, logistic_epochs => 30);
is($report->{'rows'}, 60, 'the report counts every turn');
is($report->{'train_size'} + $report->{'test_size'}, 60,
	'the chronological split covers every turn');
is($report->{'mode'}, 'chronological', 'the default split is chronological');
foreach my $name (qw(baseline perceptron_plain perceptron_rich logistic_plain logistic_rich matrix)) {
	my $m = $report->{$name};
	ok(defined $m, "$name has a result row");
	ok($m->{'accuracy'} >= 0 && $m->{'accuracy'} <= 1, "$name accuracy is a ratio");
	ok($m->{'macro_f1'} >= 0 && $m->{'macro_f1'} <= 1, "$name macro-F1 is a ratio");
	ok($m->{'latency_us'} >= 0, "$name latency is non-negative");
}
ok($report->{'baseline'}{'coverage'} >= 0 && $report->{'baseline'}{'coverage'} <= 1,
	'baseline coverage is a ratio');
foreach my $name (qw(perceptron_plain perceptron_rich logistic_plain logistic_rich matrix)) {
	is($report->{$name}{'coverage'}, 1, "$name always predicts");
}
like($report->{'perceptron_plain'}{'model_size'}, qr/weights/,
	'the perceptron reports its weights');
like($report->{'perceptron_rich'}{'model_size'}, qr/weights/,
	'the rich perceptron reports its weights');
like($report->{'logistic_plain'}{'model_size'}, qr/weights/,
	'the logistic model reports its weights');
like($report->{'matrix'}{'model_size'}, qr/floats/, 'the matrix reports its floats');
is($report->{'perceptron'}{'features'}, 'plain', 'the primary perceptron is plain by default');
is($report->{'logistic'}{'features'}, 'plain', 'the primary logistic model is plain by default');
is($report->{'matrix'}{'dim'}, 256, 'the matrix uses the requested width');

my $rich_run = guide_learn_run($rows,
	split => 0.7, epochs => 2, dim => 256, matrix_dim => 64, seed => 12345,
	logistic_dim => 256, logistic_epochs => 2, features => 'rich');
is($rich_run->{'features'}, 'rich', 'the report records the requested feature mode');
is($rich_run->{'perceptron'}{'features'}, 'rich',
	'--features rich makes the rich perceptron the primary row');
is($rich_run->{'perceptron_plain'}{'features'}, 'plain',
	'a rich run still scores and reports the plain perceptron');
is($rich_run->{'logistic_rich'}{'features'}, 'rich',
	'a rich run still scores and reports the rich logistic model');
my $sum = 0;
$sum += $_ foreach values %{ $report->{'per_action'} };
is($sum, 60, 'per-action counts sum to the turns');

# --------------------------------------------------------------- leave-one-out
my $loo = guide_learn_run($rows,
	loo => 1, epochs => 4, dim => 512, matrix_dim => 128, seed => 1,
	logistic_dim => 128, logistic_epochs => 2);
is($loo->{'mode'}, 'leave-one-out', 'LOO mode is reported');
is($loo->{'test_size'}, 60, 'LOO holds out every turn once');
is($loo->{'predictions'}, 60, 'LOO makes one prediction per turn');
ok($loo->{'perceptron'}{'accuracy'} >= 0 && $loo->{'perceptron'}{'accuracy'} <= 1,
	'LOO perceptron accuracy is a ratio');
ok($loo->{'logistic'}{'accuracy'} >= 0 && $loo->{'logistic'}{'accuracy'} <= 1,
	'LOO logistic accuracy is a ratio');
ok($loo->{'logistic_rich'}{'accuracy'} >= 0 && $loo->{'logistic_rich'}{'accuracy'} <= 1,
	'LOO rich logistic accuracy is a ratio');

# -------------------------------------------------------------------- PDL
my $available = guide_learn_pdl_load();
ok(defined $available, 'PDL status is defined even when PDL is absent');
ok(guide_learn_usage() =~ /read-only/, 'the usage text says the benchmark is read-only');
like(guide_learn_usage(), qr/--features.*plain\|rich/s, 'the usage names the feature modes');
like(guide_learn_usage(), qr/--logistic-epochs/, 'the usage names the logistic knobs');

# ------------------------------------------------- labelled-turn selection
# The live loader keeps exactly the turns the runtime learning keeps: a verdict
# of 1 or an outcome of confirmed/verified, never a thumbs-down, never
# failed/undone. A throwaway table exercises the real SQL predicate.
my $tmpdir = tempdir(CLEANUP => 1);
my $db_path = "$tmpdir/bench.db";
{
	my $dbh = DBI->connect("dbi:SQLite:dbname=$db_path", '', '',
		{ RaiseError => 1, PrintError => 0 });
	$dbh->do(q{
		create table guide_turn (
			question text, topic text, window_app text, action text,
			timestamp text, verdict text, outcome text
		)
	});
	my $ins = $dbh->prepare(
		'insert into guide_turn (question, topic, window_app, action, timestamp, verdict, outcome) values (?, ?, ?, ?, ?, ?, ?)');
	$ins->execute('how much money do i have', 'budget', 'accounting', 'money', '2000000000000', undef, 'verified');
	$ins->execute('what is on my calendar', 'appointments', 'clock', 'agenda', '2000000000001', undef, 'unverified');
	$ins->execute('what is the weather', 'weather', 'weather', 'weather', '2000000000002', '0', 'verified');
	$ins->execute('play the jazz mix', 'music', 'music', 'play_music', '2000000000003', '1', 'failed');
	$dbh->disconnect;
}
my $live = guide_learn_load_live($db_path);
is($live->{'volume'}{'total'}, 4, 'the live loader sees every seeded turn');
is($live->{'volume'}{'acting'}, 4, 'all seeded turns act');
is($live->{'volume'}{'labelled'}, 1, 'only the verified turn is a labelled success');
is_deeply([ map { $_->{'question'} } @{ $live->{'rows'} } ],
	['how much money do i have'],
	'verified is kept; unverified, a verified thumbs-down and a failed outcome are not');

done_testing();

# tests-for: scripts/guide_learn_distill.pl
# covers:    The read-only distillation pipeline for the Guide's action router.
#           The closed vocabulary is the fixture's ten actions; the template
#           expander is deterministic, grammatical, covers every action and
#           produces only valid fixture-shaped rows; the validator drops an
#           unknown action, an empty question and a one-character question; the
#           reply parser unwraps a fenced JSON object, accepts bare strings and
#           arrays, and drops an object that names a different action instead of
#           relabelling it; the seed split holds out every fourth seed and the
#           comparison pools a grouped four-fold cross-validation so all sixty
#           hand-written turns are scored; nothing synthetic derived from a
#           training seed reaches a test set and a training paraphrase that
#           duplicates a test question is removed; --self-test and the offline
#           --dry-run run with no model, no network and no torch; a non-local
#           Ollama URL is refused before any request; the committed sample
#           under t/fixtures is the first twenty rows the expander produces.
#           The live vocabulary is parameterised by the seed actions, a thin
#           action is dropped by the minimum row count, the per-seed model loop
#           caps and tags its rows with an injected chat, and the chronological
#           comparison holds out the newest 30% and reports its class mix.

use strict;
use warnings;

use FindBin;
use lib "$FindBin::Bin/lib", "t/lib";
use Test::More;
use File::Temp qw(tempdir);
use JSON::PP ();

my $root = "$FindBin::Bin/..";
require "$root/scripts/guide_learn_distill.pl";

# ------------------------------------------------------------- vocabulary
my $vocab_list = guide_distill_vocabulary();
is_deeply($vocab_list,
	[ sort qw(agenda find measure money open_app person play_music recall records weather) ],
	'the closed vocabulary is the fixture\'s ten actions');
my $vocab = guide_distill_vocab_hash($vocab_list);

# ---------------------------------------------------------- row validation
ok(guide_distill_valid_row(
	{ question => 'how much money do i have', action => 'money', topic => 'budget' },
	$vocab, {}), 'a known action with a question is a valid row');
is(guide_distill_valid_row(
	{ question => 'open the calendar', action => 'calendar' }, $vocab, {}),
	undef, 'an action outside the vocabulary is dropped');
is(guide_distill_valid_row(
	{ question => '   ', action => 'money' }, $vocab, {}),
	undef, 'a blank question is dropped');
my $trimmed = guide_distill_valid_row(
	{ question => "  what's my balance?  ", action => 'MONEY' }, $vocab, {});
is($trimmed->{'question'}, "what's my balance?", 'the question is trimmed');
is($trimmed->{'action'}, 'money', 'the action is lowercased');
is($trimmed->{'topic'}, '', 'a missing topic becomes an empty string');

# --------------------------------------------------------------- expander
my $seeds = guide_learn_fixture_rows();
my $rows_a = guide_distill_offline_rows($seeds, 4);
my $rows_b = guide_distill_offline_rows($seeds, 4);
is(scalar(@{$rows_a}), scalar(@{$rows_b}), 'the expander is deterministic in size');
is_deeply([ map { $_->{'question'} } @{$rows_a} ],
	[ map { $_->{'question'} } @{$rows_b} ],
	'the expander is deterministic in content');
cmp_ok(scalar(@{$rows_a}), '>=', 200, 'the expander yields a corpus larger than the seeds');
my (%action_count, %question_key);
my $all_valid = 1;
foreach my $row ( @{$rows_a} ) {
	$all_valid = 0 unless $vocab->{ $row->{'action'} };
	$all_valid = 0 unless length $row->{'question'};
	$action_count{ $row->{'action'} }++;
	my $key = $row->{'action'} . "\x00" . guide_distill_question_key($row->{'question'});
	$all_valid = 0 if $question_key{$key}++;
}
ok($all_valid, 'every expanded row is valid and unique');
is(scalar(keys %action_count), 10, 'every action is expanded');
like($rows_a->[0]{'question'}, qr/^please /, 'an expansion applies a lead-in');
ok(!grep({ /please .* please/ } map { $_->{'question'} } @{$rows_a}),
	'no expansion stacks "please"');

# ----------------------------------------------------------- reply parsing
my $defaults = guide_distill_defaults($seeds);
my @fenced = guide_distill_rows_from_reply(
	"Here you go:\n```json\n{\"paraphrases\": [\"what's my balance\", \"how much cash do i have\"]}\n```",
	'money', $vocab, $defaults);
is(scalar(@fenced), 2, 'a fenced JSON object parses to rows');
is($fenced[0]{'action'}, 'money', 'a bare string takes the asked action');
is($fenced[0]{'topic'}, $defaults->{'money'}{'topic'},
	'a bare string takes the action\'s default topic');
my @mixed = guide_distill_rows_from_reply(
	'[{"question":"what is on my calendar today","action":"agenda"},'
	. '{"question":"open the calendar","action":"open_app"},'
	. '{"question":"this has no action"},"where is the document"]',
	'agenda', $vocab, $defaults);
is(scalar(@mixed), 3, 'an object naming a different action is dropped');
ok(!grep({ $_->{'action'} eq 'open_app' } @mixed), 'no row keeps the drifted action');
is($mixed[2]{'action'}, 'agenda', 'a string after the object still parses');
my @none = guide_distill_rows_from_reply('no json here', 'money', $vocab, $defaults);
is(scalar(@none), 0, 'a reply with no JSON yields no rows');

# ------------------------------------------------------- split and leakage
my ($train_seeds, $held_seeds) = guide_distill_split_seeds($seeds);
is(scalar(@{$train_seeds}), 45, 'three quarters of the seeds train');
is(scalar(@{$held_seeds}), 15, 'one quarter of the seeds is held out');
my %held_ix = map { $_->{'_seed_ix'} => 1 } @{$held_seeds};
my $held_synth = guide_distill_rows_for_seed_ix($rows_a, \%held_ix);
ok(scalar(@{$held_synth}) > 0, 'held-out seeds have synthetic rows');
ok(!grep({ !$held_ix{ $_->{'_seed_ix'} } } @{$held_synth}),
	'no synthetic test row comes from a training seed');
my $cleaned = guide_distill_remove_leaks(
	[ { question => 'Play The Test Band', action => 'play_music' },
	  { question => 'play jazz', action => 'play_music' } ],
	[ { question => 'play the test band', action => 'play_music' } ]);
is_deeply($cleaned, [ { question => 'play jazz', action => 'play_music' } ],
	'a training row that duplicates a test question is removed');

# ------------------------------------------------- live vocabulary and split
is_deeply(guide_distill_vocabulary(
	[ { action => 'app' }, { action => 'APP' }, { action => 'say' } ]),
	[ 'app', 'say' ], 'the vocabulary is parameterised by the seed actions');
my ($kept, $counts, $dropped) = guide_distill_filter_actions(
	[ { action => 'app' }, { action => 'app' }, { action => 'say' } ], 2);
is(scalar(@{$kept}), 2, 'the minimum count keeps the thick action');
is($counts->{'app'}, 2, 'the action counts are reported');
is_deeply($dropped, [ 'say' ], 'a thin action is named as dropped');

my $stub_calls = 0;
my $stub = sub {
	$stub_calls++;
	return { content => '{"paraphrases": ["please tell me my balance",'
		. ' "what is my account balance?"]}' };
};
my $gen = guide_distill_model_rows_per_seed($seeds,
	vocab => $vocab_list, model => 'stub', per_seed => 2,
	max_seeds => 3, chat => $stub);
is($gen->{'calls'}, 3, 'the per-seed loop honours the seed cap');
is($gen->{'truncated'}, 'seed cap', 'the per-seed loop says why it stopped');
ok(scalar(@{ $gen->{'rows'} }) > 0, 'the per-seed loop keeps validated rows');
ok(!grep({ !defined $_->{'_seed_ix'} } @{ $gen->{'rows'} }),
	'every per-seed row keeps its seed position');
ok(!grep({ $_->{'_seed_ix'} > 2 } @{ $gen->{'rows'} }),
	'no per-seed row comes from a seed past the cap');

my $chrono = guide_distill_compare_chrono($seeds, $rows_a,
	dim => 512, epochs => 3, logistic_dim => 512, logistic_epochs => 10,
	holdout_frac => 0.3);
is($chrono->{'protocol'}{'split'}, 'chronological',
	'the chronological comparison names its split');
is($chrono->{'protocol'}{'holdout_rows'}, 18,
	'the chronological split holds out the newest 30%');
is($chrono->{'protocol'}{'train_rows'}, 42,
	'the chronological split trains on the older 70%');
my ($real_cond) = grep {
	$_->{'name'} eq 'seed-only' && $_->{'test_kind'} eq 'real'
} @{ $chrono->{'conditions'} };
ok($real_cond && $real_cond->{'test_rows'} == 18,
	'the held-out real turns are scored');
my $mix_train = $chrono->{'class_mix'}{'train'} || {};
my $mix_test = $chrono->{'class_mix'}{'test'} || {};
is(eval { my $s = 0; $s += $_ for values %{$mix_train}; $s }, 42,
	'the class mix counts the training rows');
is(eval { my $s = 0; $s += $_ for values %{$mix_test}; $s }, 18,
	'the class mix counts the held-out rows');

# ------------------------------------------------------------ self-test
my $script = "$root/scripts/guide_learn_distill.pl";
my $self_out = `$^X $script --self-test 2>&1`;
is($? >> 8, 0, '--self-test exits 0');
like($self_out, qr/self-test passed/, '--self-test reports success');
unlike($self_out, qr/^not ok/m, '--self-test has no failing assertion');

# ------------------------------------------------------------- dry run
my $tmp = tempdir(CLEANUP => 1);
my $fast = '--epochs 2 --dim 512 --logistic-epochs 5 --logistic-dim 512';
my $dry_out = `$^X $script --dry-run --json $fast 2>&1`;
is($? >> 8, 0, '--dry-run exits 0 with no model and no network');
my $report = eval { JSON::PP->new->decode($dry_out) };
ok(ref $report eq 'HASH', '--dry-run emits one JSON report');
is($report->{'protocol'}{'folds'}, 4, 'the comparison is grouped four-fold');
is($report->{'generator'}, 'the template expander', 'the report names the expander');
is(scalar(@{ $report->{'conditions'} }), 5, 'five conditions are scored');
my $bounded = 1;
foreach my $cond ( @{ $report->{'conditions'} } ) {
	foreach my $m ( @{ $cond->{'models'} } ) {
		$bounded = 0 unless defined $m->{'accuracy'}
			&& $m->{'accuracy'} >= 0 && $m->{'accuracy'} <= 1;
		$bounded = 0 unless defined $m->{'macro_f1'}
			&& $m->{'macro_f1'} >= 0 && $m->{'macro_f1'} <= 1;
	}
}
ok($bounded, 'every condition reports an accuracy and macro-F1 in [0,1]');
my ($hand) = grep {
	$_->{'name'} eq 'seed-only' && $_->{'test_kind'} eq 'hand-written'
} @{ $report->{'conditions'} };
is($hand->{'test_rows'}, 60, 'the hand-written slice pools all sixty seeds');

# ------------------------------------------------------------ corpus file
my $corpus = "$tmp/corpus.json";
my $write_out = `$^X $script --dry-run --out $corpus --out-limit 5 $fast 2>&1`;
is($? >> 8, 0, '--out writes a corpus and still prints the report');
my $written = json_file($corpus);
is(scalar(@{$written}), 5, '--out-limit writes only the requested rows');
is_deeply([ sort keys %{ $written->[0] } ],
	[ qw(action question topic window_app) ],
	'a written row has exactly the fixture shape');
ok(!grep({ !$vocab->{ $_->{'action'} } } @{$written}),
	'every written row names a vocabulary action');

# ------------------------------------------------------------ committed sample
my $sample = json_file("$root/t/fixtures/guide-learn-distill-sample.json");
my $export = guide_distill_export_rows($rows_a);
my $head = [ @{$export}[ 0 .. 19 ] ];
is_deeply($sample, $head,
	'the committed sample is the first twenty rows the expander produces');

# --------------------------------------------------------------- local only
my $bad_out = `$^X $script --url http://example.com:11434 2>&1`;
is($? >> 8, 2, 'a non-local Ollama URL is refused');
like($bad_out, qr/refusing a non-local Ollama URL/, 'the refusal explains itself');
ok(!guide_distill_assert_local('http://ollama.example.com:11434'),
	'a remote host is not accepted as local');
ok(guide_distill_assert_local('http://127.0.0.1:11434'), 'loopback is accepted');

# A timed-out transaction must be a recorded error, never a croak.
my $dead_tx = bless { error => { message => 'Inactivity timeout' } },
	'GuideDistillFakeTx';
is(guide_distill_tx_error($dead_tx), 'Inactivity timeout',
	'a transport timeout is reported as an error');
is(guide_distill_tx_response($dead_tx), undef,
	'no result is read from a failed transaction');

done_testing();

package GuideDistillFakeTx;
sub error { $_[0]{'error'} }
sub result { die 'result called on a failed transaction' }
package main;

sub json_file {
	my ($path) = @_;
	open(my $fh, '<', $path) or die "cannot read $path: $!";
	local $/;
	my $raw = <$fh>;
	close $fh;
	return JSON::PP->new->decode($raw);
}

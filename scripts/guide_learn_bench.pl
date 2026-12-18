#!/usr/bin/perl
# guide_learn_bench.pl - how much would a perceptron (or PDL) buy the Guide?
#
#   perl scripts/guide_learn_bench.pl [--live] [--db PATH] [--loo]
#       [--split F] [--epochs N] [--dim N] [--features plain|rich]
#       [--logistic-dim N] [--logistic-epochs N] [--lr F] [--l2 F]
#       [--matrix-dim N] [--seed N] [--json]
#       [--try-pdl] [--pdl-dir DIR] [--pdl-timeout N] [--help]
#
# The Guide already learns an action from the turn ledger with a bounded
# weighted word-overlap memory (guide_turn_action_hint in
# lib/JawnOS/Domain/Guide.pm). This script measures that memory against a
# hashed multi-class perceptron over the same successful acting turns, a
# multinomial logistic regression over TF-IDF features (plain or rich), and
# the same perceptron written as a pure-Perl dense matrix (the shape a PDL
# backend would take). It is a benchmark, not a product path: it never
# writes the database, a setting or a file, and it never installs PDL unless
# --try-pdl asks it to, always into a local lib under /tmp.
#
#   fixture     the default: 60 hand-written labelled turns over ten actions,
#               no database required, so the benchmark is reproducible anywhere
#   --live      read guide_turn instead. Only a turn that worked (verdict 1 or
#               outcome confirmed, never verdict 0, failed or undone) is a
#               labelled example, exactly what guide_turn_action_hint reads.
#   --loo       leave-one-out instead of the default chronological split.
#
# Output: accuracy, macro-F1, latency per prediction, model size, per-action
# counts, and the data volume (fixture vs live). The maths is in ordinary subs
# so t/597 can drive it with fixture rows and no database; main() is the CLI.
use strict;
use warnings;

use FindBin;
use Getopt::Long qw(GetOptions);
use Time::HiRes qw(time);
use File::Path qw(make_path);

# The Guide's stop list, mirrored from Guide.pm (guide_rule_candidates) so a
# token here means the same thing the ledger's hint means. Local on purpose:
# this is a benchmark over the ledger, not another writer of the domain.
my %STOP = map { $_ => 1 } qw(
	the a an and or but if then than that this these those is are was were be been
	being am do does did doing have has had having i me my we our you your he she
	it its they them their to of in on at for with from by about into over after
	before under above as so such not no yes can could would should will shall may
	might must how what when where why who whom which please tell show give get
	want need like help
);

# A fixture row's timestamp only orders the chronological split; it is not a
# real time. Each row is 60s after the last so no two sort equal.
my $FIXTURE_BASE = 1_800_000_000_000;

# ---------------------------------------------------------------- tokenising

# Lowercase, punctuation gone, one-character and stop words dropped - the same
# tokenisation guide_turn_action_hint uses.
sub guide_learn_tokens {
	my ($text) = @_;
	my $s = lc(defined $text ? "$text" : '');
	$s =~ s/[^a-z0-9\s]//g;
	my @w = grep { length($_) > 1 && !$STOP{$_} } split /\s+/, $s;
	return \@w;
}

# One stable integer per feature, independent of Perl's per-process hash seed.
# FNV-1a, masked to 32 bits.
sub guide_learn_hash {
	my ($s) = @_;
	my $h = 2166136261;
	for my $c (unpack('C*', "$s")) {
		$h ^= $c;
		$h = ($h * 16777619) & 0xFFFFFFFF;
	}
	return $h;
}

# plain: the word bag plus topic and app. rich: additionally character 3-5
# grams over each token (so "money", "monies" and "monetary" share shards) and
# a topic x app interaction. The default stays plain; --features rich asks for
# the wider set. Both modes keep the deterministic feature order.
sub guide_learn_feature_mode {
	my ($mode) = @_;
	$mode = defined $mode ? lc "$mode" : 'plain';
	return $mode eq 'rich' ? 'rich' : 'plain';
}

# The features a row contributes: its word bag plus the topic and the window
# app as single categorical features. An empty topic/app contributes nothing.
# In rich mode, each token also contributes its boundary-marked character
# 3-5 grams, and a present topic and app contribute their interaction.
sub guide_learn_features {
	my ($row, $mode) = @_;
	$mode = guide_learn_feature_mode($mode);
	my @tokens = @{ guide_learn_tokens($row->{'question'}) };
	my @f = map { 'w:' . $_ } @tokens;
	my $topic = lc(defined $row->{'topic'} ? "$row->{'topic'}" : '');
	$topic =~ s/[^a-z0-9]+//g;
	push @f, 'topic:' . $topic if length $topic;
	my $app = lc(defined $row->{'window_app'} ? "$row->{'window_app'}" : '');
	$app =~ s/[^a-z0-9]+//g;
	push @f, 'app:' . $app if length $app;
	if ($mode eq 'rich') {
		foreach my $token (@tokens) {
			my $padded = "^$token\$";
			my $len = length $padded;
			for my $n (3 .. 5) {
				next if $len < $n;
				for my $i (0 .. $len - $n) {
					push @f, "c$n:" . substr($padded, $i, $n);
				}
			}
		}
		push @f, "tx:$topic:$app" if length $topic && length $app;
	}
	return \@f;
}

# Feature names hashed into [0, dim). One bucket per feature (the hashing
# trick); a collision is a little noise, not a correctness problem.
sub guide_learn_feature_indices {
	my ($row, $dim, $mode) = @_;
	my @idx = map { guide_learn_hash($_) % $dim } @{ guide_learn_features($row, $mode) };
	return \@idx;
}

# ------------------------------------------------------ baseline: weighted memory

# A faithful local copy of guide_turn_action_hint's scoring over an explicit
# memory, so the benchmark can hold out a turn the live function could not:
# word overlap / sqrt(|new|*|old|), +0.35 for a matching topic, +0.20 for a
# matching window app, the winning action only when its score >= 0.40 and its
# margin >= 0.05. Returns { action, score, margin, confident }; action is
# undef when the memory abstains.
sub guide_learn_baseline_predict {
	my ($row, $memory) = @_;
	my $new = guide_learn_tokens($row->{'question'});
	my $out = { action => undef, score => 0, margin => 0, confident => 0 };
	return $out unless @{$new};
	my %score;
	my $topic = lc(defined $row->{'topic'} ? "$row->{'topic'}" : '');
	my $app = lc(defined $row->{'window_app'} ? "$row->{'window_app'}" : '');
	foreach my $old ( @{ $memory || [] } ) {
		next unless ref $old eq 'HASH';
		my $action = $old->{'action'} // '';
		next unless length $action;
		my $oldw = guide_learn_tokens($old->{'question'});
		next unless @{$oldw};
		my %seen = map { $_ => 1 } @{$oldw};
		my $overlap = grep { $seen{$_} } @{$new};
		next unless $overlap;
		my $sim = $overlap / sqrt(scalar(@{$new}) * scalar(@{$oldw}));
		$sim += 0.35 if length($topic) && lc($old->{'topic'} // '') eq $topic;
		$sim += 0.20 if length($app) && lc($old->{'window_app'} // '') eq $app;
		$score{$action} += $sim;
	}
	return $out unless %score;
	my @rank = sort { $score{$b} <=> $score{$a} || $a cmp $b } keys %score;
	my $top = $rank[0];
	my $margin = $score{$top} - (defined $rank[1] ? $score{$rank[1]} : 0);
	$out->{'score'} = $score{$top};
	$out->{'margin'} = $margin;
	if ($score{$top} >= 0.40 && $margin >= 0.05) {
		$out->{'action'} = $top;
		$out->{'confident'} = 1;
	}
	return $out;
}

# ------------------------------------------------------------ perceptron

# Deterministic Fisher-Yates; no reliance on Perl's process-random hash order.
sub guide_learn_shuffle {
	my ($arr, $seed) = @_;
	my $state = $seed & 0x7FFFFFFF;
	$state = 1 unless $state;
	for (my $i = $#{$arr}; $i > 0; $i--) {
		$state = (1103515245 * $state + 12345) & 0x7FFFFFFF;
		my $j = $state % ($i + 1);
		@{$arr}[$i, $j] = @{$arr}[$j, $i];
	}
	return $arr;
}

sub guide_learn_classes {
	my ($rows) = @_;
	my %seen;
	$seen{$_->{'action'}} = 1 foreach @{ $rows || [] };
	return [ sort keys %seen ];
}

# Train a multi-class linear perceptron over hashed features. Each row is a
# labelled example; every mistake moves +1 on the true class and -1 on the
# predicted class for each active feature. Few epochs, a fixed seed and a
# fixed class order make the run reproducible.
sub guide_learn_train_perceptron {
	my ($rows, %opt) = @_;
	my $dim = (defined $opt{'dim'} && $opt{'dim'} > 0) ? int($opt{'dim'}) : 4096;
	my $epochs = (defined $opt{'epochs'} && $opt{'epochs'} > 0) ? int($opt{'epochs'}) : 8;
	my $seed = defined $opt{'seed'} ? int($opt{'seed'}) : 12345;
	my $features = guide_learn_feature_mode($opt{'features'});
	my $classes = guide_learn_classes($rows);
	my %class_ix;
	@class_ix{ @{$classes} } = 0 .. $#{$classes};
	my @weights = map { {} } @{$classes};
	my @feat = map { guide_learn_feature_indices($_, $dim, $features) } @{$rows};
	my $order = [ 0 .. $#{$rows} ];
	for my $epoch (1 .. $epochs) {
		guide_learn_shuffle($order, $seed + $epoch);
		foreach my $i ( @{$order} ) {
			my $row = $rows->[$i];
			next unless defined $row && defined $row->{'action'};
			my ( $best, $best_c ) = (-1e300, 0);
			for my $c (0 .. $#{$classes}) {
				my $s = 0;
				$s += $weights[$c]{$_} // 0 foreach @{ $feat[$i] };
				if ($s > $best) { $best = $s; $best_c = $c }
			}
			my $true = $class_ix{ $row->{'action'} };
			next if $true == $best_c;
			foreach my $f ( @{ $feat[$i] } ) {
				$weights[$true]{$f} = ($weights[$true]{$f} // 0) + 1;
				$weights[$best_c]{$f} = ($weights[$best_c]{$f} // 0) - 1;
			}
		}
	}
	my $nonzero = 0;
	$nonzero += scalar(keys %{$_}) for @weights;
	return {
		kind => 'perceptron',
		classes => $classes,
		class_ix => \%class_ix,
		dim => $dim,
		features => $features,
		weights => \@weights,
		nonzero => $nonzero,
		size_bytes => $nonzero * 8,
	};
}

sub guide_learn_predict_perceptron {
	my ($model, $row) = @_;
	my $feat = guide_learn_feature_indices($row, $model->{'dim'}, $model->{'features'});
	my ($best, $best_c) = (-1e300, 0);
	for my $c (0 .. $#{$model->{'classes'}}) {
		my $s = 0;
		$s += $model->{'weights'}[$c]{$_} // 0 foreach @{$feat};
		if ($s > $best) { $best = $s; $best_c = $c }
	}
	return $model->{'classes'}[$best_c];
}

# --------------------------------------- logistic regression (softmax, L2)

# A multinomial logistic regression over TF-IDF features, in pure Perl. Each
# training fold computes document frequency on its own training rows only
# (a feature that appears in most turns carries little weight), L2-normalises
# each row vector, initialises every observed bucket from a seeded LCG, and
# descends the softmax cross-entropy with L2 regularisation. Shuffling and
# initialisation use the same deterministic LCG as the perceptron, so a rerun
# with the same seed and rows is identical.
sub guide_learn_train_logistic {
	my ($rows, %opt) = @_;
	my $dim = (defined $opt{'dim'} && $opt{'dim'} > 0) ? int($opt{'dim'}) : 4096;
	my $epochs = (defined $opt{'logistic_epochs'} && $opt{'logistic_epochs'} > 0)
		? int($opt{'logistic_epochs'}) : 120;
	my $lr = (defined $opt{'lr'} && $opt{'lr'} > 0) ? $opt{'lr'} : 0.5;
	my $l2 = (defined $opt{'l2'} && $opt{'l2'} >= 0) ? $opt{'l2'} : 0.001;
	my $seed = defined $opt{'seed'} ? int($opt{'seed'}) : 12345;
	my $features = guide_learn_feature_mode($opt{'features'});
	my $classes = guide_learn_classes($rows);
	my %class_ix;
	@class_ix{ @{$classes} } = 0 .. $#{$classes};
	my $n = scalar @{$rows};
	return {
		kind => 'logistic', classes => $classes, class_ix => \%class_ix,
		dim => $dim, features => $features, weights => [], nonzero => 0,
		size_bytes => 0,
	} unless $n;

	# Term frequency per bucket, then document frequency over the training rows.
	my @tf;
	my @df = (0) x $dim;
	foreach my $row ( @{$rows} ) {
		my %count;
		$count{$_}++ foreach @{ guide_learn_feature_indices($row, $dim, $features) };
		push @tf, \%count;
		$df[$_]++ for keys %count;
	}
	my @idf = map { log((1 + $n) / (1 + $df[$_])) + 1 } 0 .. $dim - 1;

	# Each row as a sparse, L2-normalised TF-IDF vector: bucket => weight.
	my @x;
	foreach my $count ( @tf ) {
		my %v = map { $_ => $count->{$_} * $idf[$_] } keys %{$count};
		my $norm = 0;
		$norm += $v{$_} * $v{$_} for keys %v;
		$norm = sqrt($norm);
		$norm = 1 unless $norm > 0;
		$v{$_} /= $norm for keys %v;
		push @x, \%v;
	}

	# Seeded small init on the buckets training actually sees (an unseen bucket
	# stays zero, and its absence is not counted in the model size).
	my @W = map { [ (0) x $dim ] } @{$classes};
	my $state = $seed & 0x7FFFFFFF;
	$state = 1 unless $state;
	for my $d (0 .. $dim - 1) {
		next unless $df[$d];
		for my $c (0 .. $#{$classes}) {
			$state = (1103515245 * $state + 12345) & 0x7FFFFFFF;
			$W[$c][$d] = (($state % 2001) - 1000) / 100000;
		}
	}

	my $order = [ 0 .. $n - 1 ];
	my $prev_loss;
	for my $epoch (1 .. $epochs) {
		guide_learn_shuffle($order, $seed + $epoch);
		my $loss = 0;
		foreach my $i ( @{$order} ) {
			my $row = $rows->[$i];
			my $true = $class_ix{ $row->{'action'} };
			next unless defined $true;
			my $xv = $x[$i];
			my @buckets = sort { $a <=> $b } keys %{$xv};
			my @scores = (0) x scalar @{$classes};
			foreach my $c (0 .. $#{$classes}) {
				my $wc = $W[$c];
				my $s = 0;
				$s += $wc->[$_] * $xv->{$_} foreach @buckets;
				$scores[$c] = $s;
			}
			my $max = $scores[0];
			$max = $_ > $max ? $_ : $max foreach @scores;
			my @p = map { exp($_ - $max) } @scores;
			my $sum = 0;
			$sum += $_ foreach @p;
			$sum = 1 unless $sum > 0;
			@p = map { $_ / $sum } @p;
			$loss += -log(($p[$true] // 0) + 1e-12);
			foreach my $c (0 .. $#{$classes}) {
				my $g = $p[$c] - ($c == $true ? 1 : 0);
				my $wc = $W[$c];
				foreach my $d (@buckets) {
					$wc->[$d] -= $lr * ($g * $xv->{$d} + $l2 * $wc->[$d]);
				}
			}
		}
		$loss /= $n;
		last if defined $prev_loss && abs($prev_loss - $loss) < 1e-7;
		$prev_loss = $loss;
	}

	my $nonzero = 0;
	foreach my $wc ( @W ) {
		$nonzero++ foreach grep { abs($_) > 1e-9 } @{$wc};
	}
	return {
		kind => 'logistic',
		classes => $classes,
		class_ix => \%class_ix,
		dim => $dim,
		features => $features,
		weights => \@W,
		nonzero => $nonzero,
		size_bytes => $nonzero * 8,
	};
}

sub guide_learn_predict_logistic {
	my ($model, $row) = @_;
	my $feat = guide_learn_feature_indices($row, $model->{'dim'}, $model->{'features'});
	my %count;
	$count{$_}++ foreach @{$feat};
	my $n = scalar @{$model->{'classes'}};
	return undef unless $n;
	my @scores = (0) x $n;
	my @buckets = sort { $a <=> $b } keys %count;
	for my $c (0 .. $n - 1) {
		my $wc = $model->{'weights'}[$c];
		my $s = 0;
		$s += $wc->[$_] * $count{$_} foreach @buckets;
		$scores[$c] = $s;
	}
	my ($best, $best_c) = (-1e300, 0);
	for my $c (0 .. $n - 1) {
		if ($scores[$c] > $best) { $best = $scores[$c]; $best_c = $c }
	}
	return $model->{'classes'}[$best_c];
}

# ---------------------------------------- the same model as a dense matrix

# Multi-class perceptron over a dense C x dim weight matrix in pure Perl. This
# is the shape a PDL backend would accelerate: matrix-vector products and row
# updates. Kept in the benchmark so the comparison runs even where PDL is not
# installed (it is not, and installing it is a large C/Fortran build).
sub guide_learn_train_matrix {
	my ($rows, %opt) = @_;
	my $dim = (defined $opt{'dim'} && $opt{'dim'} > 0) ? int($opt{'dim'}) : 512;
	my $epochs = (defined $opt{'epochs'} && $opt{'epochs'} > 0) ? int($opt{'epochs'}) : 6;
	my $seed = defined $opt{'seed'} ? int($opt{'seed'}) : 12345;
	my $classes = guide_learn_classes($rows);
	my %class_ix;
	@class_ix{ @{$classes} } = 0 .. $#{$classes};
	my @W = map { [ (0) x $dim ] } @{$classes};
	my @feat = map { guide_learn_feature_indices($_, $dim) } @{$rows};
	my $order = [ 0 .. $#{$rows} ];
	for my $epoch (1 .. $epochs) {
		guide_learn_shuffle($order, $seed + $epoch);
		foreach my $i ( @{$order} ) {
			my $row = $rows->[$i];
			next unless defined $row && defined $row->{'action'};
			my @x = (0) x $dim;
			$x[$_]++ foreach @{ $feat[$i] };
			my ( $best, $best_c ) = (-1e300, 0);
			for my $c (0 .. $#{$classes}) {
				my $wr = $W[$c];
				my $s = 0;
				for my $d (0 .. $dim - 1) {
					next unless $x[$d];
					$s += $wr->[$d] * $x[$d];
				}
				if ($s > $best) { $best = $s; $best_c = $c }
			}
			my $true = $class_ix{ $row->{'action'} };
			next if $true == $best_c;
			for my $d (0 .. $dim - 1) {
				next unless $x[$d];
				$W[$true][$d] += $x[$d];
				$W[$best_c][$d] -= $x[$d];
			}
		}
	}
	return {
		kind => 'matrix',
		classes => $classes,
		class_ix => \%class_ix,
		dim => $dim,
		W => \@W,
		nonzero => scalar(@{$classes}) * $dim,
		size_bytes => scalar(@{$classes}) * $dim * 8,
	};
}

sub guide_learn_predict_matrix {
	my ($model, $row) = @_;
	my $feat = guide_learn_feature_indices($row, $model->{'dim'});
	my @x = (0) x $model->{'dim'};
	$x[$_]++ foreach @{$feat};
	my ( $best, $best_c ) = (-1e300, 0);
	my $W = $model->{'W'};
	for my $c (0 .. $#{$model->{'classes'}}) {
		my $wr = $W->[$c];
		my $s = 0;
		for my $d (0 .. $model->{'dim'} - 1) {
			next unless $x[$d];
			$s += $wr->[$d] * $x[$d];
		}
		if ($s > $best) { $best = $s; $best_c = $c }
	}
	return $model->{'classes'}[$best_c];
}

# ----------------------------------------------------------------- metrics

sub guide_learn_accuracy {
	my ($truth, $pred) = @_;
	return 0 unless @{$truth};
	my $ok = 0;
	for my $i (0 .. $#{$truth}) {
		$ok++ if defined $pred->[$i] && $pred->[$i] eq $truth->[$i];
	}
	return $ok / scalar(@{$truth});
}

# Macro-F1 over the classes that appear in the held-out truth. An undef
# prediction counts as a miss for the true class and never as a prediction.
sub guide_learn_macro_f1 {
	my ($truth, $pred) = @_;
	return 0 unless @{$truth};
	my (%support, %tp, %fp, %fn);
	$support{$_}++ foreach @{$truth};
	for my $i (0 .. $#{$truth}) {
		my $t = $truth->[$i];
		my $p = $pred->[$i];
		if (defined $p && $p eq $t) { $tp{$t}++ }
		else {
			$fn{$t}++;
			$fp{$p}++ if defined $p;
		}
	}
	my @classes = grep { $support{$_} } sort keys %support;
	return 0 unless @classes;
	my $sum = 0;
	foreach my $c (@classes) {
		my $a = $tp{$c} // 0;
		my $b = $fp{$c} // 0;
		my $d = $fn{$c} // 0;
		$sum += (2 * $a) / (2 * $a + $b + $d) if ($a + $b + $d);
	}
	return $sum / scalar(@classes);
}

sub guide_learn_majority {
	my ($rows) = @_;
	my %count;
	$count{ $_->{'action'} }++ foreach @{ $rows || [] };
	my @rank = sort { $count{$b} <=> $count{$a} || $a cmp $b } keys %count;
	return @rank ? $rank[0] : undef;
}

# --------------------------------------------------------------- evaluation

# Split the rows chronologically (default) or leave one out, and score each
# model on the held-out turns. The baseline gets the same held-out view: its
# memory is the fold's training turns, never the test turn.
sub guide_learn_evaluate {
	my ($rows, %opt) = @_;
	my $n = scalar @{$rows};
	return { error => 'need at least two labelled turns' } if $n < 2;
	my $loo = $opt{'loo'} ? 1 : 0;
	my $primary = guide_learn_feature_mode($opt{'features'});
	my $frac = (defined $opt{'split'} && $opt{'split'} > 0 && $opt{'split'} < 1)
		? $opt{'split'} : 0.7;
	my @folds;
	if ($loo) {
		for my $i (0 .. $n - 1) {
			my @train = @{$rows}[ 0 .. $i - 1, $i + 1 .. $n - 1 ];
			push @folds, { train => \@train, test => [ $rows->[$i] ] };
		}
	}
	else {
		my $ntest = int($n * (1 - $frac) + 0.5);
		$ntest = 1 if $ntest < 1;
		$ntest = $n - 1 if $ntest >= $n;
		my $ntrain = $n - $ntest;
		push @folds, {
			train => [ @{$rows}[ 0 .. $ntrain - 1 ] ],
			test  => [ @{$rows}[ $ntrain .. $n - 1 ] ],
		};
	}

	my (@truth, @base_conf, @base_fallback, @perc, @perc_rich, @logi, @logi_rich, @mat);
	my ($base_us, $perc_us, $perc_rich_us, $logi_us, $logi_rich_us, $mat_us) = (0) x 6;
	my ($base_train_s, $perc_train_s, $perc_rich_train_s, $logi_train_s, $logi_rich_train_s, $mat_train_s) = (0) x 6;
	my ($perc_nz, $perc_bytes, $perc_rich_nz, $perc_rich_bytes);
	my ($logi_nz, $logi_bytes, $logi_rich_nz, $logi_rich_bytes);
	my ($mat_nz, $mat_bytes, $mat_dim) = (0, 0, 0);

	foreach my $fold ( @folds ) {
		my $train = $fold->{'train'};
		my $maj = guide_learn_majority($train);

		my $t0 = time;
		my $perc_model = guide_learn_train_perceptron($train,
			dim => $opt{'dim'}, epochs => $opt{'epochs'}, seed => $opt{'seed'},
			features => 'plain');
		$perc_train_s += time - $t0;
		$perc_nz = $perc_model->{'nonzero'};
		$perc_bytes = $perc_model->{'size_bytes'};

		my $t0r = time;
		my $perc_rich_model = guide_learn_train_perceptron($train,
			dim => $opt{'dim'}, epochs => $opt{'epochs'}, seed => $opt{'seed'},
			features => 'rich');
		$perc_rich_train_s += time - $t0r;
		$perc_rich_nz = $perc_rich_model->{'nonzero'};
		$perc_rich_bytes = $perc_rich_model->{'size_bytes'};

		my $tl = time;
		my $logi_model = guide_learn_train_logistic($train,
			dim => $opt{'logistic_dim'}, logistic_epochs => $opt{'logistic_epochs'},
			lr => $opt{'lr'}, l2 => $opt{'l2'}, seed => $opt{'seed'},
			features => 'plain');
		$logi_train_s += time - $tl;
		$logi_nz = $logi_model->{'nonzero'};
		$logi_bytes = $logi_model->{'size_bytes'};

		my $tlr = time;
		my $logi_rich_model = guide_learn_train_logistic($train,
			dim => $opt{'logistic_dim'}, logistic_epochs => $opt{'logistic_epochs'},
			lr => $opt{'lr'}, l2 => $opt{'l2'}, seed => $opt{'seed'},
			features => 'rich');
		$logi_rich_train_s += time - $tlr;
		$logi_rich_nz = $logi_rich_model->{'nonzero'};
		$logi_rich_bytes = $logi_rich_model->{'size_bytes'};

		my $t1 = time;
		my $mat_model = guide_learn_train_matrix($train,
			dim => $opt{'matrix_dim'}, epochs => $opt{'epochs'}, seed => $opt{'seed'});
		$mat_train_s += time - $t1;
		$mat_nz = $mat_model->{'nonzero'};
		$mat_bytes = $mat_model->{'size_bytes'};
		$mat_dim = $mat_model->{'dim'};

		foreach my $row ( @{ $fold->{'test'} } ) {
			push @truth, $row->{'action'};

			my $t2 = time;
			my $b = guide_learn_baseline_predict($row, $train);
			$base_us += (time - $t2) * 1e6;
			push @base_conf, $b->{'action'};
			push @base_fallback, defined $b->{'action'} ? $b->{'action'} : $maj;

			my $t3 = time;
			push @perc, guide_learn_predict_perceptron($perc_model, $row);
			$perc_us += (time - $t3) * 1e6;

			my $t3r = time;
			push @perc_rich, guide_learn_predict_perceptron($perc_rich_model, $row);
			$perc_rich_us += (time - $t3r) * 1e6;

			my $t3l = time;
			push @logi, guide_learn_predict_logistic($logi_model, $row);
			$logi_us += (time - $t3l) * 1e6;

			my $t3lr = time;
			push @logi_rich, guide_learn_predict_logistic($logi_rich_model, $row);
			$logi_rich_us += (time - $t3lr) * 1e6;

			my $t4 = time;
			push @mat, guide_learn_predict_matrix($mat_model, $row);
			$mat_us += (time - $t4) * 1e6;
		}
	}

	my $pred_n = scalar @truth;
	my $covered = grep { defined $_ } @base_conf;
	my $base_acc = guide_learn_accuracy(\@truth, \@base_fallback);
	my $base_conf_acc = guide_learn_accuracy(\@truth, \@base_conf);
	my $result = {
		mode => $loo ? 'leave-one-out' : 'chronological',
		features => $primary,
		split => $loo ? undef : $frac,
		predictions => $pred_n,
		train_size => $loo ? $n - 1 : scalar(@{ $folds[0]{'train'} }),
		test_size => $loo ? $n : scalar(@{ $folds[0]{'test'} }),
		baseline => {
			accuracy => $base_conf_acc,
			accuracy_fallback => $base_acc,
			coverage => $pred_n ? $covered / $pred_n : 0,
			macro_f1 => guide_learn_macro_f1(\@truth, \@base_fallback),
			latency_us => $pred_n ? $base_us / $pred_n : 0,
			train_s => $base_train_s,
			model_size => ( $loo ? $n - 1 : scalar(@{ $folds[0]{'train'} }) ) . ' turns',
		},
		perceptron_plain => {
			features => 'plain',
			accuracy => guide_learn_accuracy(\@truth, \@perc),
			coverage => 1,
			macro_f1 => guide_learn_macro_f1(\@truth, \@perc),
			latency_us => $pred_n ? $perc_us / $pred_n : 0,
			train_s => $perc_train_s,
			nonzero => $perc_nz,
			size_bytes => $perc_bytes,
			model_size => $perc_nz . ' weights (~' . _kb($perc_bytes) . ')',
		},
		logistic_plain => {
			features => 'plain',
			accuracy => guide_learn_accuracy(\@truth, \@logi),
			coverage => 1,
			macro_f1 => guide_learn_macro_f1(\@truth, \@logi),
			latency_us => $pred_n ? $logi_us / $pred_n : 0,
			train_s => $logi_train_s,
			nonzero => $logi_nz,
			size_bytes => $logi_bytes,
			model_size => $logi_nz . ' weights (~' . _kb($logi_bytes) . ')',
		},
		matrix => {
			accuracy => guide_learn_accuracy(\@truth, \@mat),
			coverage => 1,
			macro_f1 => guide_learn_macro_f1(\@truth, \@mat),
			latency_us => $pred_n ? $mat_us / $pred_n : 0,
			train_s => $mat_train_s,
			nonzero => $mat_nz,
			size_bytes => $mat_bytes,
			model_size => $mat_nz . ' floats (~' . _kb($mat_bytes) . ')',
			dim => $mat_dim,
		},
	};
	$result->{'perceptron_rich'} = {
		features => 'rich',
		accuracy => guide_learn_accuracy(\@truth, \@perc_rich),
		coverage => 1,
		macro_f1 => guide_learn_macro_f1(\@truth, \@perc_rich),
		latency_us => $pred_n ? $perc_rich_us / $pred_n : 0,
		train_s => $perc_rich_train_s,
		nonzero => $perc_rich_nz,
		size_bytes => $perc_rich_bytes,
		model_size => $perc_rich_nz . ' weights (~' . _kb($perc_rich_bytes) . ')',
	};
	$result->{'logistic_rich'} = {
		features => 'rich',
		accuracy => guide_learn_accuracy(\@truth, \@logi_rich),
		coverage => 1,
		macro_f1 => guide_learn_macro_f1(\@truth, \@logi_rich),
		latency_us => $pred_n ? $logi_rich_us / $pred_n : 0,
		train_s => $logi_rich_train_s,
		nonzero => $logi_rich_nz,
		size_bytes => $logi_rich_bytes,
		model_size => $logi_rich_nz . ' weights (~' . _kb($logi_rich_bytes) . ')',
	};
	# Stable aliases: --features picks which variant the plain names point at;
	# both variants are always scored and reported under their explicit names.
	$result->{'perceptron'} = $result->{'perceptron_' . $primary};
	$result->{'logistic'} = $result->{'logistic_' . $primary};
	return $result;
}

sub _kb { my ($b) = @_; return sprintf('%.1f KB', $b / 1024) }

# ------------------------------------------------------------------ fixture

# Sixty labelled acting turns over ten actions, six paraphrases each, with the
# topic and window app the ledger would carry. Round-robin order interleaves
# the actions, so a chronological split holds every action out at least once.
# Some rows deliberately carry no topic or app, so a model cannot pass on the
# categorical features alone.
sub guide_learn_fixture_rows {
	my %spec = (
		money => [
			[ 'how much money do i have available', 'budget', 'accounting' ],
			[ 'what is my account balance', 'budget', 'accounting' ],
			[ 'how much did i spend this month', 'budget', '' ],
			[ 'what bills are due', 'budget', 'accounting' ],
			[ 'what is my net worth', '', '' ],
			[ 'how long will my money last', 'budget', '' ],
		],
		agenda => [
			[ 'what is on my calendar today', 'appointments', 'clock' ],
			[ 'what appointments do i have tomorrow', 'appointments', 'clock' ],
			[ 'what is my next appointment', 'appointments', '' ],
			[ 'what is on my schedule this week', 'appointments', 'clock' ],
			[ 'do i have anything on friday', '', '' ],
			[ 'list my meetings for today', 'appointments', '' ],
		],
		recall => [
			[ 'how much programming have i done this week', 'recall', 'clock' ],
			[ 'how much time did i spend exercising', 'recall', '' ],
			[ 'what was i doing at 3pm yesterday', 'recall', 'clock' ],
			[ 'who did i spend the most time with this month', 'recall', '' ],
			[ 'how many hours have i spent on the computer', '', '' ],
			[ 'how much time did i spend vaping this week', 'recall', '' ],
		],
		measure => [
			[ 'what is my latest weight', 'measures', 'measures' ],
			[ 'how many steps did i take today', 'measures', 'measures' ],
			[ 'how far did i walk this week', 'measures', '' ],
			[ 'how did i sleep last night', 'measures', 'health' ],
			[ 'what did i measure today', '', '' ],
			[ 'what is my weight trend', 'measures', '' ],
		],
		records => [
			[ 'show me my notes from yesterday', 'records', 'records' ],
			[ 'list my appointments for last week', 'records', 'records' ],
			[ 'how many times did i visit the park', 'records', '' ],
			[ 'show me the evaluation results', 'records', '' ],
			[ 'list my recent measurements', '', '' ],
			[ 'show me the place fixes from today', 'records', 'records' ],
		],
		person => [
			[ 'what is alex morgan\'s phone number', 'people', 'people' ],
			[ 'when is my mom\'s birthday', 'people', '' ],
			[ 'how do i know casey', 'people', 'people' ],
			[ 'what is sam\'s email', '', '' ],
			[ 'what is alex\'s relationship to me', 'people', '' ],
			[ 'what is my sister\'s phone number', 'people', 'people' ],
		],
		find => [
			[ 'find the file about the roof', 'files', 'files' ],
			[ 'where is the document about taxes', 'files', 'files' ],
			[ 'search my records for the lease', 'files', '' ],
			[ 'find the photo from the wedding', '', '' ],
			[ 'where did i save the budget spreadsheet', 'files', '' ],
			[ 'find anything about the kitchen renovation', 'files', 'files' ],
		],
		weather => [
			[ 'what is the weather today', 'weather', 'weather' ],
			[ 'will it rain tomorrow', 'weather', 'weather' ],
			[ 'what was the weather last march', 'weather', '' ],
			[ 'how windy is it outside', '', '' ],
			[ 'what is the high temperature tomorrow', 'weather', '' ],
			[ 'was it warmer last year', 'weather', 'weather' ],
		],
		play_music => [
			[ 'play the test band', 'music', 'music' ],
			[ 'play my workout playlist', 'music', 'music' ],
			[ 'put on some jazz', '', '' ],
			[ 'play the next episode of the test show', 'music', 'music' ],
			[ 'shuffle my favorite songs', 'music', '' ],
			[ 'play some music for dinner', '', 'music' ],
		],
		open_app => [
			[ 'open the gallery', 'apps', 'manager' ],
			[ 'open the music app', 'apps', 'music' ],
			[ 'open the camera', 'apps', 'manager' ],
			[ 'open my notes', '', '' ],
			[ 'open the calendar app', 'apps', 'clock' ],
			[ 'open the market app', 'apps', 'market' ],
		],
	);
	my @order = qw(money agenda recall measure records person find weather play_music open_app);
	my @rows;
	my $i = 0;
	for my $round (0 .. 5) {
		foreach my $action (@order) {
			my $r = $spec{$action}[$round];
			push @rows, {
				question => $r->[0],
				topic => $r->[1],
				window_app => $r->[2],
				action => $action,
				timestamp => $FIXTURE_BASE + $i++ * 60000,
			};
		}
	}
	return \@rows;
}

# ---------------------------------------------------------------------- PDL

# PDL is not in the tree's package set and `perl -MPDL` fails here. --try-pdl
# makes the one local attempt the benchmark records: cpanm into a throwaway
# lib under /tmp, never the system Perl, under a hard timeout. The result is
# reported whether or not it installed.
sub guide_learn_try_pdl_install {
	my (%opt) = @_;
	my $dir = $opt{'dir'} || '/tmp/jawnos-pdl-local';
	my $seconds = (defined $opt{'seconds'} && $opt{'seconds'} > 0) ? int($opt{'seconds'}) : 240;
	my $cpanm;
	foreach my $p ( split /:/, ($ENV{'PATH'} || '') ) {
		my $c = "$p/cpanm";
		$cpanm = $c, last if -x $c;
	}
	return { installed => 0, tried => 1, note => 'cpanm not found on PATH' } unless $cpanm;
	my $timeout;
	foreach my $p ( split /:/, ($ENV{'PATH'} || '') ) {
		my $c = "$p/timeout";
		$timeout = $c, last if -x $c;
	}
	eval { make_path($dir) };
	my $log = "$dir/cpanm.log";
	my @cmd = ($cpanm, '--quiet', '--notest', '--local-lib-contained', $dir, 'PDL');
	unshift @cmd, ($timeout, $seconds . 's') if $timeout;
	my $t0 = time;
	my $pid = open(my $fh, '-|');
	if (!defined $pid) {
		return { installed => 0, tried => 1, note => "cannot fork cpanm: $!" };
	}
	if (!$pid) {
		open(STDOUT, '>', $log) or exit 127;
		open(STDERR, '>&', \*STDOUT);
		exec @cmd;
		exit 127;
	}
	local $/;
	my $out = <$fh>;
	close $fh;
	my $rc = $? >> 8;
	my $secs = time - $t0;
	my $lib = "$dir/lib/perl5";
	my $ok = 0;
	if ($rc == 0) {
		$ok = system('perl', '-I', $lib, '-MPDL', '-e', '1') == 0;
	}
	my $note = $ok
		? 'installed into ' . $dir
		: ( $rc == 124 ? "timed out after ${seconds}s; see $log"
			: "cpanm exited $rc; see $log" );
	return {
		installed => $ok ? 1 : 0,
		tried => 1,
		rc => $rc,
		seconds => $secs + 0,
		dir => $dir,
		lib => $lib,
		log => $log,
		note => $note,
	};
}

# Load PDL from a local lib if one is there. Returns 1 on success.
sub guide_learn_pdl_load {
	my ($lib) = @_;
	return 0 unless defined $lib && length $lib;
	unshift @INC, glob("$lib/*"), $lib;
	return eval { require PDL; 1 } ? 1 : 0;
}

# The same dense linear model with PDL matrices. Only called when PDL loaded;
# any failure is reported and the pure-Perl matrix row still stands.
sub guide_learn_train_pdl {
	my ($rows, %opt) = @_;
	my $dim = (defined $opt{'dim'} && $opt{'dim'} > 0) ? int($opt{'dim'}) : 512;
	my $epochs = (defined $opt{'epochs'} && $opt{'epochs'} > 0) ? int($opt{'epochs'}) : 6;
	my $seed = defined $opt{'seed'} ? int($opt{'seed'}) : 12345;
	my $classes = guide_learn_classes($rows);
	my %class_ix;
	@class_ix{ @{$classes} } = 0 .. $#{$classes};
	my $W = PDL->zeroes(scalar(@{$classes}), $dim);
	my @feat = map { guide_learn_feature_indices($_, $dim) } @{$rows};
	my $order = [ 0 .. $#{$rows} ];
	for my $epoch (1 .. $epochs) {
		guide_learn_shuffle($order, $seed + $epoch);
		foreach my $i ( @{$order} ) {
			my $row = $rows->[$i];
			next unless defined $row && defined $row->{'action'};
			my @x = (0) x $dim;
			$x[$_]++ foreach @{ $feat[$i] };
			my $xv = PDL->pdl(@x);
			my $scores = $W x $xv;
			my $pred = $scores->maximum_ind;
			my $true = $class_ix{ $row->{'action'} };
			next if $pred == $true;
			$W->slice("($true),:") += $xv;
			$W->slice("($pred),:") -= $xv;
		}
	}
	return { kind => 'pdl', classes => $classes, class_ix => \%class_ix, dim => $dim, W => $W };
}

sub guide_learn_predict_pdl {
	my ($model, $row) = @_;
	my $feat = guide_learn_feature_indices($row, $model->{'dim'});
	my @x = (0) x $model->{'dim'};
	$x[$_]++ foreach @{$feat};
	my $scores = $model->{'W'} x PDL->pdl(@x);
	my $ix = $scores->maximum_ind;
	return $model->{'classes'}[$ix];
}

# ------------------------------------------------------------------- source

# Read the labelled turns from the live ledger, read-only. Returns
# { rows, volume } where volume counts every turn, every acting turn, and the
# labelled successes the hint can learn from. A machine with a young ledger
# can legitimately return zero rows.
sub guide_learn_load_live {
	my ($path) = @_;
	$path = "$FindBin::Bin/../database/jawnos.db" unless defined $path && length $path;
	return { error => "no database at $path", rows => [], volume => { total => 0, acting => 0, labelled => 0 } }
		unless -e $path;
	require DBI;
	my $dsn = "dbi:SQLite:uri=file:$path?mode=ro";
	my $dbh = eval {
		DBI->connect($dsn, '', '', { RaiseError => 1, PrintError => 0, sqlite_unicode => 1 });
	};
	return { error => "cannot open $path read-only: $@", rows => [], volume => { total => 0, acting => 0, labelled => 0 } }
		unless $dbh;
	# A fixture table may predate the shadow path column; a table that cannot hold
	# a shadow row needs no filter for one.
	my $has_path = 0;
	my $cols = eval { $dbh->selectall_arrayref('pragma table_info(guide_turn)', { Slice => {} }) };
	if (ref $cols eq 'ARRAY') {
		$has_path = (grep { ref $_ eq 'HASH' && ($_->{'name'} // '') eq 'path' } @{$cols}) ? 1 : 0;
	}
	my $not_shadow = $has_path ? "coalesce(path, '') <> 'semantic_shadow'" : '1 = 1';
	my $total = eval { $dbh->selectrow_array("select count(*) from guide_turn where $not_shadow") } // 0;
	my $acting = eval { $dbh->selectrow_array("select count(*) from guide_turn where action is not null and action <> '' and $not_shadow") } // 0;
	my $success = "(verdict = '1' or outcome in ('confirmed', 'verified')) and (verdict is null or verdict <> '0') and (outcome is null or outcome not in ('failed', 'undone'))";
	my $labelled = eval { $dbh->selectrow_array("select count(*) from guide_turn where action is not null and action <> '' and $not_shadow and $success") } // 0;
	my $sth = eval {
		$dbh->prepare("select question, topic, window_app, action, timestamp from guide_turn where action is not null and action <> '' and $not_shadow and $success order by cast(timestamp as integer) asc");
	};
	my @rows;
	if ($sth) {
		eval { $sth->execute; @rows = @{ $sth->fetchall_arrayref({}) } };
	}
	eval { $dbh->disconnect };
	return {
		rows => \@rows,
		volume => { total => $total + 0, acting => $acting + 0, labelled => $labelled + 0 },
		path => $path,
	};
}

# ------------------------------------------------------------------- report

sub guide_learn_run {
	my ($rows, %opt) = @_;
	$rows = [] unless ref $rows eq 'ARRAY';
	my $source = $opt{'source'} || 'fixture';
	my %per_action;
	$per_action{ $_->{'action'} }++ foreach @{$rows};
	my $result = guide_learn_evaluate($rows, %opt);
	$result->{'source'} = $source;
	$result->{'volume'} = $opt{'volume'} if ref $opt{'volume'} eq 'HASH';
	$result->{'rows'} = scalar @{$rows};
	$result->{'per_action'} = \%per_action;
	return $result;
}

sub _pct { my ($x) = @_; return sprintf('%.0f%%', 100 * $x) }
sub _us { my ($x) = @_; return sprintf('%.0f us', $x) }

sub guide_learn_report_text {
	my ($r) = @_;
	my @out;
	my $v = $r->{'volume'} || {};
	push @out, '== data ==';
	push @out, 'source: ' . ($r->{'source'} || 'fixture');
	if ($r->{'source'} eq 'live') {
		push @out, 'ledger: ' . ($v->{'total'} // 0) . ' turns, '
			. ($v->{'acting'} // 0) . ' acting, '
			. ($v->{'labelled'} // 0) . ' labelled successes';
	}
	if ($r->{'error'}) {
		push @out, 'error: ' . $r->{'error'};
		return join("\n", @out) . "\n";
	}
	push @out, 'turns: ' . $r->{'rows'} . ' (train ' . $r->{'train_size'}
		. ', test ' . $r->{'test_size'} . ', ' . $r->{'mode'}
		. (defined $r->{'split'} ? ' split ' . $r->{'split'} : '') . ')';
	my $pa = $r->{'per_action'} || {};
	push @out, 'actions: ' . join(', ', map { $_ . ' ' . $pa->{$_} } sort keys %{$pa});
	push @out, '';
	push @out, '== results ==';
	push @out, sprintf('%-18s %8s %9s %9s %9s %9s  %s',
		'model', 'accuracy', 'fallback', 'coverage', 'macro-F1', 'latency', 'size');
	my $b = $r->{'baseline'};
	push @out, sprintf('%-18s %8s %9s %9s %9s %9s  %s',
		'weighted-memory', _pct($b->{'accuracy'}), _pct($b->{'accuracy_fallback'}),
		_pct($b->{'coverage'}), sprintf('%.2f', $b->{'macro_f1'}),
		_us($b->{'latency_us'}), $b->{'model_size'});
	my @rows = (
		[ 'perceptron plain', $r->{'perceptron_plain'} ],
		[ 'perceptron rich',  $r->{'perceptron_rich'} ],
		[ 'logistic plain',   $r->{'logistic_plain'} ],
		[ 'logistic rich',    $r->{'logistic_rich'} ],
	);
	foreach my $pair (@rows) {
		my $m = $pair->[1];
		push @out, sprintf('%-18s %8s %9s %9s %9s %9s  %s',
			$pair->[0], _pct($m->{'accuracy'}), '-', _pct($m->{'coverage'} // 1),
			sprintf('%.2f', $m->{'macro_f1'}), _us($m->{'latency_us'}), $m->{'model_size'});
	}
	my $m = $r->{'matrix'};
	push @out, sprintf('%-18s %8s %9s %9s %9s %9s  %s',
		'matrix (pure Perl)', _pct($m->{'accuracy'}), '-', _pct($m->{'coverage'} // 1),
		sprintf('%.2f', $m->{'macro_f1'}), _us($m->{'latency_us'}), $m->{'model_size'});
	push @out, '';
	push @out, 'train time: baseline 0s, perceptron plain '
		. sprintf('%.2f', $r->{'perceptron_plain'}{'train_s'}) . 's, perceptron rich '
		. sprintf('%.2f', $r->{'perceptron_rich'}{'train_s'}) . 's, logistic plain '
		. sprintf('%.2f', $r->{'logistic_plain'}{'train_s'}) . 's, logistic rich '
		. sprintf('%.2f', $r->{'logistic_rich'}{'train_s'}) . 's, matrix '
		. sprintf('%.2f', $m->{'train_s'}) . 's';
	return join("\n", @out) . "\n";
}

# ---------------------------------------------------------------------- CLI

sub guide_learn_usage {
	return <<'USAGE';
guide_learn_bench.pl - weighted memory vs a perceptron (and PDL) for the Guide (read-only)

  perl scripts/guide_learn_bench.pl [--live] [--db PATH] [--loo]
      [--split F] [--epochs N] [--dim N] [--features plain|rich]
      [--logistic-dim N] [--logistic-epochs N] [--lr F] [--l2 F]
      [--matrix-dim N] [--seed N] [--json] [--try-pdl] [--pdl-dir DIR]
      [--pdl-timeout N] [--help]

  (no flags)    score the embedded 60-turn fixture; no database needed
  --live        read guide_turn instead (only labelled successes teach)
  --db PATH     the ledger to read with --live (default database/jawnos.db)
  --loo         leave-one-out instead of the chronological split
  --split F     chronological train fraction (default 0.7)
  --epochs N    perceptron epochs (default 8)
  --dim N       hashed feature buckets (default 4096)
  --features    plain word/topic/app features (default) or rich, which adds
                character 3-5 grams and a topic x app interaction; a rich run
                scores and prints both plain and rich rows
  --logistic-dim N    logistic regression buckets (default 4096)
  --logistic-epochs N logistic epochs (default 120, stops on convergence)
  --lr F        logistic learning rate (default 0.5)
  --l2 F        logistic L2 regularisation (default 0.001)
  --matrix-dim N dense matrix columns (default 512)
  --seed N      shuffle and init seed (default 12345)
  --json        print the report as one JSON object
  --try-pdl     attempt a local PDL install into /tmp (never system Perl)
  --pdl-dir     where that local lib goes (default /tmp/jawnos-pdl-local)
  --pdl-timeout seconds to allow cpanm (default 240)

Compares the current weighted word-overlap memory (a local copy of
guide_turn_action_hint) with a hashed multi-class perceptron, a multinomial
logistic regression over TF-IDF features, and the same perceptron as a
pure-Perl dense matrix. Prints accuracy, macro-F1, coverage, latency, model
size, per-action counts and data volume. Writes nothing.
USAGE
}

sub guide_learn_main {
	my (@argv) = @_;
	my ($live, $db, $loo, $split, $epochs, $dim, $features, $matrix_dim, $seed, $json, $help);
	my ($logistic_dim, $logistic_epochs, $lr, $l2);
	my ($try_pdl, $pdl_dir, $pdl_timeout);
	$split = 0.7;
	$epochs = 8;
	$dim = 4096;
	$features = 'plain';
	$logistic_dim = 4096;
	$logistic_epochs = 120;
	$lr = 0.5;
	$l2 = 0.001;
	$matrix_dim = 512;
	$seed = 12345;
	$pdl_dir = '/tmp/jawnos-pdl-local';
	$pdl_timeout = 240;
	GetOptions(
		'live'         => \$live,
		'db=s'         => \$db,
		'loo'          => \$loo,
		'split=f'      => \$split,
		'epochs=i'     => \$epochs,
		'dim=i'        => \$dim,
		'features=s'   => \$features,
		'logistic-dim=i'    => \$logistic_dim,
		'logistic-epochs=i' => \$logistic_epochs,
		'lr=f'         => \$lr,
		'l2=f'         => \$l2,
		'matrix-dim=i' => \$matrix_dim,
		'seed=i'       => \$seed,
		'json'         => \$json,
		'try-pdl'      => \$try_pdl,
		'pdl-dir=s'    => \$pdl_dir,
		'pdl-timeout=i'=> \$pdl_timeout,
		'help|h'       => \$help,
	) or do { print STDERR "run --help for usage\n"; return 2 };

	if ($help) {
		print guide_learn_usage();
		return 0;
	}

	my ($rows, $source, $volume, $pdl);
	if ($live) {
		my $l = guide_learn_load_live($db);
		if ($l->{'error'}) {
			print STDERR 'guide-learn-bench: ' . $l->{'error'} . "\n";
			$rows = [];
		}
		else {
			$rows = $l->{'rows'};
		}
		$source = 'live';
		$volume = $l->{'volume'};
	}
	else {
		$rows = guide_learn_fixture_rows();
		$source = 'fixture';
		$volume = { total => scalar(@{$rows}), acting => scalar(@{$rows}), labelled => scalar(@{$rows}) };
	}

	$pdl = { available => guide_learn_pdl_load(), tried => 0, note => 'not attempted (pass --try-pdl)' };
	if ($try_pdl) {
		$pdl = guide_learn_try_pdl_install(dir => $pdl_dir, seconds => $pdl_timeout);
		$pdl->{'available'} = $pdl->{'installed'}
			? guide_learn_pdl_load($pdl->{'lib'}) : 0;
	}
	elsif (guide_learn_pdl_load()) {
		$pdl = { available => 1, tried => 0, note => 'PDL already loadable' };
	}

	my $report = guide_learn_run($rows,
		source => $source,
		volume => $volume,
		loo => $loo,
		split => $split,
		epochs => $epochs,
		dim => $dim,
		features => $features,
		logistic_dim => $logistic_dim,
		logistic_epochs => $logistic_epochs,
		lr => $lr,
		l2 => $l2,
		matrix_dim => $matrix_dim,
		seed => $seed,
	);
	$report->{'pdl'} = $pdl;

	if ($json) {
		require JSON::PP;
		print JSON::PP->new->canonical->encode($report), "\n";
		return 0;
	}

	print guide_learn_report_text($report);
	if ($live && !@{$rows}) {
		print "\nNo labelled successes in the ledger: a perceptron has nothing to train on\n"
			. "and neither does the current weighted memory. The fixture run is the only\n"
			. "benchmark available until successful acting turns accumulate.\n";
		return 0;
	}
	print "\nPDL: " . ($pdl->{'available'} ? 'available' : 'not available')
		. ' - ' . ($pdl->{'note'} || '') . "\n";
	return 0;
}

exit(guide_learn_main(@ARGV)) unless caller;

1;

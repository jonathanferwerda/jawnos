#!/usr/bin/perl

# Benchmark embedders on Evaluation report retrieval.
#
#   perl qa/evaluation-index/bench.pl [--fixture FILE] [--models a,b,c] [--json]
#   perl qa/evaluation-index/bench.pl --reports reports.json --queries queries.json
#
# One document per Evaluation report, one query per natural-language question.
# The score is cosine over the shipped embedding call (subs::ai_embedding_texts),
# so a model that wins here is a model the Evaluation index can actually use.
#
# The default fixture is synthetic and committed (fixture.json): 15 reports and
# 60 queries, four per report, with direct, paraphrase, measure, correlation,
# typo and prediction shapes. --reports/--queries accept the same shapes for a
# local live export; the harness never writes the corpus or a database. It reads
# the embedding endpoint from JAWNOS_OLLAMA_EMBED_URL, defaulting to the local
# Ollama, and writes nothing.
#
# Output: top-1/3/5 and MRR overall and per query shape, with build and query
# seconds. --json is the machine form.

use strict;
use warnings;
no warnings 'once';
use utf8;

use FindBin;
use Cwd ();
use JSON::PP ();
use Time::HiRes qw(time);

my @args = @ARGV;
my $root = Cwd::abs_path("$FindBin::Bin/../..") || "$FindBin::Bin/../..";
my $fixture = "$FindBin::Bin/fixture.json";
my $reports_file = '';
my $queries_file = '';
my $json = 0;
my $help = 0;
my $self_test = 0;
my $batch = 32;
my $timeout = 300;
my @models;
my @rest;
while (@args) {
	my $a = shift @args;
	if ($a eq '--root') { $root = shift @args; next; }
	if ($a eq '--fixture') { $fixture = shift @args; next; }
	if ($a eq '--reports') { $reports_file = shift @args; next; }
	if ($a eq '--queries') { $queries_file = shift @args; next; }
	if ($a eq '--models') {
		my $v = shift @args;
		@models = grep { length } split /,/, ($v // '');
		next;
	}
	if ($a eq '--model') { push @models, shift @args; next; }
	if ($a eq '--batch') { $batch = shift @args; next; }
	if ($a eq '--timeout') { $timeout = shift @args; next; }
	if ($a eq '--json') { $json = 1; next; }
	if ($a eq '--self-test') { $self_test = 1; next; }
	if ($a eq '--help' || $a eq '-h') { $help = 1; next; }
	push @rest, $a;
}
@models = qw(nomic-embed-text granite-embedding:278m mxbai-embed-large all-minilm qwen3-embedding:0.6b)
	unless @models;
$batch = 32 unless $batch =~ /^\d+$/ && $batch > 0;
$timeout = 300 unless $timeout =~ /^\d+$/ && $timeout > 0;

if ($help) {
	print <<'USAGE';
evaluation-index bench - compare embedders on Evaluation report retrieval

  perl qa/evaluation-index/bench.pl [--fixture FILE] [--models a,b,c] [--json]
  perl qa/evaluation-index/bench.pl --reports FILE --queries FILE [--models a,b,c]

  --fixture FILE  the combined corpus and query file (default fixture.json)
  --reports FILE  a JSON array of { id, text } reports
  --queries FILE  a JSON array of { q, target, group } queries
  --models LIST   comma-separated Ollama embedding models
  --batch N       texts per embedding request (default 32)
  --timeout N     seconds one embedding request may take (default 300)
  --json          print one JSON object
  --self-test     validate the fixture and the scoring maths, no Ollama
  --help          this text

Reads the local Ollama unless JAWNOS_OLLAMA_EMBED_URL is set. Writes nothing.
USAGE
	exit 0;
}

sub read_json {
	my ($path) = @_;
	open(my $fh, '<', $path) or die "bench: cannot read $path: $!\n";
	local $/;
	my $raw = <$fh>;
	close $fh;
	my $data = eval { JSON::PP->new->utf8->decode($raw) };
	die "bench: $path is not valid JSON: $@\n" unless ref $data;
	return $data;
}

my ($reports, $queries);
if (length $reports_file || length $queries_file) {
	die "bench: --reports and --queries go together\n"
		unless length $reports_file && length $queries_file;
	$reports = read_json($reports_file);
	$queries = read_json($queries_file);
}
else {
	my $data = read_json($fixture);
	$reports = $data->{'reports'};
	$queries = $data->{'queries'};
}
die "bench: the fixtures use array roots\n"
	unless ref $reports eq 'ARRAY' && ref $queries eq 'ARRAY';
die "bench: no reports or queries\n" unless @{$reports} && @{$queries};

my %report_ids;
foreach my $report ( @{$reports} ) {
	die "bench: a report has no id or text\n"
		unless ref $report eq 'HASH' && defined $report->{'id'} && length $report->{'id'}
			&& defined $report->{'text'} && length $report->{'text'};
	die "bench: duplicate report id $report->{'id'}\n" if $report_ids{ $report->{'id'} }++;
}
foreach my $query ( @{$queries} ) {
	die "bench: a query is not { q, target, group }\n"
		unless ref $query eq 'HASH' && defined $query->{'q'} && defined $query->{'target'};
	die "bench: query targets a missing report: $query->{'target'}\n"
		unless $report_ids{ $query->{'target'} };
}

if ($self_test) {
	my @fake_reports = ( { id => 'a' }, { id => 'b' }, { id => 'c' } );
	my @fake_vectors = ( [ 1, 0, 0 ], [ 0, 1, 0 ], [ 0, 0, 1 ] );
	my $first = _score_one([ 1, 0, 0 ], \@fake_vectors, 'a', \@fake_reports);
	die "bench self-test: a perfect match did not rank 1\n" unless $first->{'rank'} == 1;
	my $third = _score_one([ 0, 0, 1 ], \@fake_vectors, 'c', \@fake_reports);
	die "bench self-test: the third vector did not rank 1\n" unless $third->{'rank'} == 1;
	my $bad = _score_one([ 1, 0, 0 ], \@fake_vectors, 'c', \@fake_reports);
	die "bench self-test: a mismatch ranked first\n" unless $bad->{'rank'} == 3;
	my $norm = _normalize([ 3, 4 ]);
	die "bench self-test: normalize failed\n"
		unless ref $norm eq 'ARRAY' && abs($norm->[0] - 0.6) < 1e-9 && abs($norm->[1] - 0.8) < 1e-9;
	my $n = scalar @{$queries};
	my %groups;
	my %per_report;
	$groups{ $_->{'group'} || 'other' }++ for @{$queries};
	$per_report{ $_->{'target'} }++ for @{$queries};
	die "bench self-test: the fixture does not hold 60 queries\n" unless $n == 60;
	die "bench self-test: a report has no queries\n"
		if grep { ($per_report{$_->{'id'}} || 0) < 1 } @{$reports};
	print 'self-test OK: ' . scalar(@{$reports}) . ' reports, ' . $n . ' queries, '
		. scalar(keys %groups) . " groups\n";
	exit 0;
}

chdir $root or die "bench: cannot chdir to $root: $!\n";
unshift @INC, "$root/lib";
require JawnOS;
my $app = JawnOS->new;
$ENV{'JAWNOS_OLLAMA_EMBED_URL'} = 'http://127.0.0.1:11434/api/embed'
	unless defined $ENV{'JAWNOS_OLLAMA_EMBED_URL'} && length $ENV{'JAWNOS_OLLAMA_EMBED_URL'};
{
	no warnings 'redefine';
	*subs::suds_grabber = sub { '' };
}

my @report_text = map { _bench_text($_->{'text'}) } @{$reports};
my @query_text = map { _bench_text($_->{'q'}) } @{$queries};

sub _bench_text {
	my ($text) = @_;
	$text = '' unless defined $text;
	$text =~ s/\s+/ /g;
	$text =~ s/^\s+|\s+$//g;
	$text = substr($text, 0, 4000);
	return $text;
}

sub _normalize {
	my ($vector) = @_;
	return undef unless ref $vector eq 'ARRAY' && @{$vector};
	my $sum = 0;
	$sum += $_ * $_ for @{$vector};
	my $n = sqrt($sum);
	return undef unless $n > 0;
	return [ map { $_ / $n } @{$vector} ];
}

sub _cosine {
	my ($a, $b) = @_;
	return 0 unless ref $a eq 'ARRAY' && ref $b eq 'ARRAY' && @{$a} == @{$b};
	my $sum = 0;
	for my $i (0 .. $#{$a}) { $sum += $a->[$i] * $b->[$i] }
	return $sum;
}

sub _score_one {
	my ($query_vector, $report_vectors, $target, $reports) = @_;
	my @scores = map { _cosine($query_vector, $_) } @{$report_vectors};
	my @order = sort { $scores[$b] <=> $scores[$a] } 0 .. $#scores;
	my $rank = 0;
	for my $i (0 .. $#order) {
		if ($reports->[ $order[$i] ]->{'id'} eq $target) { $rank = $i + 1; last }
	}
	return { rank => $rank, top => [ map { $reports->[ $order[$_] ]->{'id'} } @order[0 .. ($#order < 4 ? $#order : 4)] ] };
}

sub _empty_score {
	return { n => 0, top1 => 0, top3 => 0, top5 => 0, mrr => 0 };
}

sub _add_score {
	my ($score, $row) = @_;
	$score->{'n'}++;
	my $rank = $row->{'rank'} || 0;
	$score->{'top1'}++ if $rank == 1;
	$score->{'top3'}++ if $rank && $rank <= 3;
	$score->{'top5'}++ if $rank && $rank <= 5;
	$score->{'mrr'} += $rank ? 1 / $rank : 0;
}

sub _finish_score {
	my ($score) = @_;
	my $n = $score->{'n'} || 0;
	return { n => 0, top1 => 0, top3 => 0, top5 => 0, mrr => 0 } unless $n;
	return {
		n => $n,
		top1 => $score->{'top1'},
		top3 => $score->{'top3'},
		top5 => $score->{'top5'},
		mrr => sprintf('%.3f', $score->{'mrr'} / $n),
		top1_pct => int($score->{'top1'} / $n * 100 + 0.5),
		top3_pct => int($score->{'top3'} / $n * 100 + 0.5),
		top5_pct => int($score->{'top5'} / $n * 100 + 0.5),
	};
}

my @results;
foreach my $model ( @models ) {
	my $build_start = time;
	my $report_embed = &subs::ai_embedding_texts(\@report_text, $model, {
		batch => $batch, connect_timeout => 10, request_timeout => $timeout,
	});
	my $build_s = time - $build_start;
	if (ref($report_embed) ne 'HASH' || !$report_embed->{'ok'}) {
		push @results, { model => $model, error => ($report_embed->{'error'} || 'report embedding failed') };
		next;
	}
	my $query_start = time;
	my $query_embed = &subs::ai_embedding_texts(\@query_text, $model, {
		batch => $batch, connect_timeout => 10, request_timeout => $timeout,
	});
	my $query_s = time - $query_start;
	if (ref($query_embed) ne 'HASH' || !$query_embed->{'ok'}) {
		push @results, { model => $model, error => ($query_embed->{'error'} || 'query embedding failed') };
		next;
	}
	my @report_vectors = grep { defined } map { _normalize($_) } @{ $report_embed->{'embeddings'} || [] };
	my @query_vectors = grep { defined } map { _normalize($_) } @{ $query_embed->{'embeddings'} || [] };
	if (@report_vectors != @{$reports} || @query_vectors != @{$queries}) {
		push @results, { model => $model, error => 'the embedding service returned the wrong number of vectors' };
		next;
	}
	my %groups;
	my $overall = _empty_score();
	my @misses;
	for my $i (0 .. $#{$queries}) {
		my $row = _score_one($query_vectors[$i], \@report_vectors, $queries->[$i]->{'target'}, $reports);
		_add_score($overall, $row);
		my $group = $queries->[$i]->{'group'} || 'other';
		$groups{$group} ||= _empty_score();
		_add_score($groups{$group}, $row);
		push @misses, {
			q => $queries->[$i]->{'q'},
			target => $queries->[$i]->{'target'},
			group => $group,
			rank => $row->{'rank'},
			top => $row->{'top'},
		} unless $row->{'rank'} == 1;
	}
	my %group_out = map { $_ => _finish_score($groups{$_}) } sort keys %groups;
	push @results, {
		model => $model,
		dim => $report_embed->{'dim'} || 0,
		build_s => sprintf('%.2f', $build_s),
		query_s => sprintf('%.2f', $query_s),
		overall => _finish_score($overall),
		groups => \%group_out,
		misses => \@misses,
	};
}

if ($json) {
	print JSON::PP->new->canonical->encode({
		reports => scalar @{$reports},
		queries => scalar @{$queries},
		models => \@results,
	}), "\n";
	exit 0;
}

print 'Evaluation report retrieval - ' . scalar(@{$reports}) . ' reports, '
	. scalar(@{$queries}) . " queries\n";
print "Writes nothing.\n\n";
printf "%-28s %4s %8s %8s %7s %7s %7s %7s\n",
	'model', 'dim', 'build s', 'query s', 'top1', 'top3', 'top5', 'mrr';
foreach my $result ( @results ) {
	if ($result->{'error'}) {
		printf "%-28s  %s\n", $result->{'model'}, $result->{'error'};
		next;
	}
	my $o = $result->{'overall'};
	printf "%-28s %4d %8s %8s %3d/%-3d %3d/%-3d %3d/%-3d %7s\n",
		$result->{'model'}, $result->{'dim'}, $result->{'build_s'}, $result->{'query_s'},
		$o->{'top1'}, $o->{'n'}, $o->{'top3'}, $o->{'n'}, $o->{'top5'}, $o->{'n'}, $o->{'mrr'};
}
print "\nBy query shape:\n";
foreach my $result ( @results ) {
	next if $result->{'error'};
	print '  ' . $result->{'model'} . "\n";
	foreach my $group ( sort keys %{ $result->{'groups'} } ) {
		my $g = $result->{'groups'}->{$group};
		printf "    %-12s top1 %2d/%-2d  top3 %2d/%-2d  top5 %2d/%-2d  mrr %s\n",
			$group, $g->{'top1'}, $g->{'n'}, $g->{'top3'}, $g->{'n'}, $g->{'top5'}, $g->{'n'}, $g->{'mrr'};
	}
}
print "\ndone - nothing written.\n";
exit 0;

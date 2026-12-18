#!/usr/bin/perl

# Benchmark the embedders behind the Guide's help semantic index.
#
#   perl qa/help-semantic/bench.pl [--models a,b,c] [--json]
#   perl qa/help-semantic/bench.pl --backend hashed
#   perl qa/help-semantic/bench.pl --self-test
#
# This runs the SHIPPED path, not a copy of it: subs::semantic_build and
# subs::semantic_query (lib/JawnOS/Domain/Semantic.pm). One row per embedder:
# build the synthetic fixture into a temp index, then ask every fixture query
# and score the expected topic at top-1/3/5 and MRR. The default models are the
# three house candidates; nomic-embed-text is the measured default in
# docs/semantic-retrieval.md and all-minilm is the faster candidate under test.
#
# The fixture is synthetic (fixture.json): 22 short help topics and 39 queries
# with direct, paraphrase, typo and multi-word shapes. The live house catalogue
# is never read and the live index is never written. The only files touched are
# /tmp/bench-help-*.index.json. Ollama is read through ai_embedding_texts via
# JAWNOS_OLLAMA_EMBED_URL (default http://127.0.0.1:11434/api/embed); when it is
# unavailable each model reports a skip object instead of failing the run.
#
# --backend hashed builds the offline baseline alone and needs no Ollama.
# --self-test builds that baseline, asserts a known paraphrase ranks its target
# in the top three, and never makes an embedding call.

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
my $backend = 'ollama';
my $limit = 5;
my $dim = 512;
my $json = 0;
my $self_test = 0;
my $help = 0;
my @models;
while (@args) {
	my $a = shift @args;
	if ($a eq '--root') { $root = shift @args; next; }
	if ($a eq '--fixture') { $fixture = shift @args; next; }
	if ($a eq '--backend') { $backend = lc(shift(@args) // ''); next; }
	if ($a eq '--models') {
		my $v = shift @args;
		@models = grep { length } split /,/, ($v // '');
		next;
	}
	if ($a eq '--model') { push @models, shift @args; next; }
	if ($a eq '--limit') { $limit = shift @args; next; }
	if ($a eq '--dim') { $dim = shift @args; next; }
	if ($a eq '--json') { $json = 1; next; }
	if ($a eq '--self-test') { $self_test = 1; next; }
	if ($a eq '--help' || $a eq '-h') { $help = 1; next; }
	die "bench: unknown argument $a (try --help)\n";
}
@models = qw(all-minilm nomic-embed-text granite-embedding:278m) unless @models;
$limit = 5 unless $limit =~ /^\d+$/ && $limit > 0;
# Top-5 is a reported metric, so the query path always asks for at least five.
$limit = 5 if $limit < 5;
$dim = 512 unless $dim =~ /^\d+$/ && $dim >= 64 && $dim <= 4096;
$backend = 'ollama' unless $backend eq 'hashed' || $backend eq 'ollama';

if ($help) {
	print <<'USAGE';
help-semantic bench - compare embedders on the Guide help index

  perl qa/help-semantic/bench.pl [--models a,b,c] [--json]
  perl qa/help-semantic/bench.pl --backend hashed [--dim N] [--json]
  perl qa/help-semantic/bench.pl --self-test

  --root DIR      the JawnOS checkout to load (default this worktree)
  --fixture FILE  the synthetic corpus and query file (default fixture.json)
  --backend NAME  ollama (default) or hashed
  --models LIST   comma-separated Ollama embedding models
                  (default all-minilm,nomic-embed-text,granite-embedding:278m)
  --model NAME    one model; repeatable
  --limit N       matches to score, at least 5 (default 5)
  --dim N         hashed index width (default 512)
  --json          print one JSON object
  --self-test     build the hashed baseline, assert a paraphrase, no Ollama
  --help          this text

Reads Ollama from JAWNOS_OLLAMA_EMBED_URL, defaulting to the local endpoint.
Writes only /tmp/bench-help-*.index.json; the live index is never touched.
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

sub _clean_error {
	my ($error) = @_;
	$error = '' unless defined $error && !ref $error;
	$error =~ s/\s+/ /g;
	$error =~ s/^\s+|\s+$//g;
	$error = substr($error, 0, 300) if length($error) > 300;
	return $error;
}

sub _looks_unavailable {
	my ($error) = @_;
	$error = _clean_error($error);
	return 1 if $error =~ /(?:connection refused|failed to connect|could not connect|cannot connect|no route|unavailable|tim(?:ed? ?out|eout)|name or service not known|temporary failure in name resolution|api key)/i;
	return 0;
}

sub _slug {
	my ($name) = @_;
	my $slug = lc($name // '');
	$slug =~ s/[^a-z0-9]+/_/g;
	$slug =~ s/^_+|_+$//g;
	return length($slug) ? $slug : 'model';
}

my $fixture_data = read_json($fixture);
my $documents = $fixture_data->{'documents'};
my $queries = $fixture_data->{'queries'};
die "bench: the fixture needs documents and queries arrays\n"
	unless ref $documents eq 'ARRAY' && ref $queries eq 'ARRAY';
die "bench: no documents or queries\n" unless @{$documents} && @{$queries};

my %doc_id;
foreach my $doc (@{$documents}) {
	die "bench: a document is not { id, title, text }\n"
		unless ref $doc eq 'HASH' && defined $doc->{'id'} && length $doc->{'id'}
			&& defined $doc->{'title'} && defined $doc->{'text'};
	die "bench: duplicate document id $doc->{'id'}\n" if $doc_id{ $doc->{'id'} }++;
}
foreach my $query (@{$queries}) {
	die "bench: a query is not { q, target, group }\n"
		unless ref $query eq 'HASH' && defined $query->{'q'} && defined $query->{'target'};
	die "bench: query targets a missing document: $query->{'target'}\n"
		unless $doc_id{ $query->{'target'} };
	$query->{'group'} = 'other' unless defined $query->{'group'} && length $query->{'group'};
}

# Load the shipped domain layer the way t/1211 does: no app instance, no
# database, no live index. The domain loader is the map that resolves the
# semantic subs; the engine and help files seed the catalogue helpers.
sub load_help_domain {
	my ($root) = @_;
	chdir $root or die "bench: cannot chdir to $root: $!\n";
	unshift @INC, "$root/lib";
	require './perl/gb/03_engines_and_tools.pl';
	require './perl/help.pl';
	require JawnOS::Domain::Loader;
	return;
}

sub _empty_score {
	return { n => 0, top1 => 0, top3 => 0, top5 => 0, mrr_sum => 0 };
}

sub _add_rank {
	my ($score, $rank) = @_;
	$score->{'n'}++;
	$score->{'top1'}++ if $rank == 1;
	$score->{'top3'}++ if $rank && $rank <= 3;
	$score->{'top5'}++ if $rank && $rank <= 5;
	$score->{'mrr_sum'} += $rank ? 1 / $rank : 0;
	return;
}

sub _pct {
	my ($part, $n) = @_;
	return 0 unless $n;
	return int($part / $n * 100 + 0.5);
}

sub _finish_score {
	my ($score) = @_;
	my $n = $score->{'n'} || 0;
	return {
		n => 0, top1 => 0, top3 => 0, top5 => 0,
		top1_pct => 0, top3_pct => 0, top5_pct => 0, mrr => 0,
	} unless $n;
	return {
		n => $n,
		top1 => $score->{'top1'},
		top3 => $score->{'top3'},
		top5 => $score->{'top5'},
		top1_pct => _pct($score->{'top1'}, $n),
		top3_pct => _pct($score->{'top3'}, $n),
		top5_pct => _pct($score->{'top5'}, $n),
		mrr => sprintf('%.3f', $score->{'mrr_sum'} / $n),
	};
}

sub _rank_of {
	my ($matches, $target) = @_;
	for my $i (0 .. $#{$matches}) {
		return $i + 1 if (($matches->[$i]{'id'} // '') eq $target);
	}
	return 0;
}

# Score one built index with the shipped query path. A rank of 0 means the
# target was not in the returned window; it is counted as a miss, never dropped.
sub score_index {
	my ($path, $base) = @_;
	my $overall = _empty_score();
	my %groups;
	my @misses;
	my $query_errors = 0;
	my $first_error = '';
	my $started = time;
	foreach my $query (@{$queries}) {
		my $result = subs::semantic_query($query->{'q'}, { path => $path, limit => $limit });
		my @matches = ref($result) eq 'HASH' && ref($result->{'matches'}) eq 'ARRAY'
			? @{ $result->{'matches'} } : ();
		if (!(ref($result) eq 'HASH' && $result->{'ok'})) {
			$query_errors++;
			$first_error = _clean_error(ref($result) eq 'HASH' ? $result->{'error'} : 'query failed')
				unless length $first_error;
		}
		my $rank = _rank_of(\@matches, $query->{'target'});
		my $group = $query->{'group'} || 'other';
		$groups{$group} ||= _empty_score();
		_add_rank($overall, $rank);
		_add_rank($groups{$group}, $rank);
		next if $rank == 1;
		push @misses, {
			q => $query->{'q'},
			target => $query->{'target'},
			group => $group,
			rank => $rank,
			got => [ map { $_->{'id'} // '' } @matches[0 .. ($#matches < 4 ? $#matches : 4)] ],
		};
	}
	my $elapsed_ms = (time - $started) * 1000;
	my %group_out = map { $_ => _finish_score($groups{$_}) } sort keys %groups;
	my %out = %{$base};
	$out{'ok'} = 1;
	$out{'overall'} = _finish_score($overall);
	$out{'groups'} = \%group_out;
	$out{'query_ms'} = sprintf('%.2f', $elapsed_ms / (scalar @{$queries} || 1));
	$out{'misses'} = \@misses;
	$out{'query_errors'} = $query_errors;
	$out{'query_error'} = $first_error if length $first_error;
	return \%out;
}

sub index_bytes {
	my ($path, $built) = @_;
	my $bytes = -s $path;
	$bytes = $built->{'bytes'} if !defined $bytes && ref $built eq 'HASH';
	return int($bytes || 0);
}

sub run_hashed {
	my ($path) = @_;
	my $started = time;
	my $built = subs::semantic_build({ documents => $documents, dim => $dim, path => $path });
	my $build_s = time - $started;
	unless (ref($built) eq 'HASH' && $built->{'ok'}) {
		return {
			backend => 'hashed',
			model => 'hashed',
			ok => 0,
			skipped => 0,
			error => _clean_error(ref($built) eq 'HASH' ? $built->{'error'} : 'hashed build failed'),
		};
	}
	return score_index($path, {
		backend => 'hashed',
		model => 'hashed',
		dim => int($built->{'dim'} || $dim),
		embedded => 0,
		build_s => sprintf('%.2f', $build_s),
		index_bytes => index_bytes($path, $built),
	});
}

sub run_model {
	my ($model) = @_;
	my $warm = eval {
		subs::ai_embedding_texts(['warmup'], $model, {
			batch => 1, connect_timeout => 5, request_timeout => 120,
		});
	};
	unless (ref($warm) eq 'HASH' && $warm->{'ok'}) {
		my $error = ref($warm) eq 'HASH' ? $warm->{'error'} : $@;
		$error = 'the embedding service is unavailable' unless defined $error && length $error;
		return {
			backend => 'ollama',
			model => $model,
			ok => 0,
			skipped => _looks_unavailable($error) ? 1 : 0,
			error => _clean_error($error),
		};
	}

	my $path = '/tmp/bench-help-' . _slug($model) . '.index.json';
	unlink $path if -e $path;
	# A failed model build arms the shipped short cooldown. Clear it so the next
	# candidate gets its own attempt instead of inheriting the previous error.
	$subs::SEMANTIC_EMBED_FAIL_UNTIL = 0;
	my $started = time;
	my $built = subs::semantic_build({
		documents => $documents,
		backend => 'ollama',
		model => $model,
		path => $path,
		batch => 32,
		request_timeout => 300,
	});
	my $build_s = time - $started;
	unless (ref($built) eq 'HASH' && $built->{'ok'}) {
		my $error = ref($built) eq 'HASH' ? $built->{'error'} : 'build failed';
		$error = 'the embedding service is unavailable' unless defined $error && length $error;
		return {
			backend => 'ollama',
			model => $model,
			ok => 0,
			skipped => _looks_unavailable($error) ? 1 : 0,
			error => _clean_error($error),
		};
	}
	return score_index($path, {
		backend => 'ollama',
		model => $model,
		dim => int($built->{'dim'} || 0),
		embedded => int($built->{'embedded'} || 0),
		build_s => sprintf('%.2f', $build_s),
		index_bytes => index_bytes($path, $built),
		path => $path,
	});
}

sub print_table {
	my ($results) = @_;
	my $doc_count = scalar @{$documents};
	my $query_count = scalar @{$queries};
	print "Guide help index - $doc_count topics, $query_count queries, limit $limit\n";
	print "Fixture: $fixture\n";
	print "Writes only /tmp/bench-help-*.index.json; the live index is untouched.\n\n";
	printf "%-8s %-26s %5s %9s %9s %9s %8s %8s %8s %7s\n",
		'backend', 'model', 'dim', 'build s', 'query ms', 'index KB', 'top1', 'top3', 'top5', 'mrr';
	foreach my $result (@{$results}) {
		my $label = ($result->{'model'} // '') eq 'hashed' ? 'hashed' : $result->{'model'};
		if (!$result->{'ok'}) {
			my $tag = $result->{'skipped'} ? 'skipped' : 'error';
			printf "%-8s %-26s  %s: %s\n", ($result->{'backend'} // ''), $label, $tag, ($result->{'error'} // 'unknown');
			next;
		}
		my $o = $result->{'overall'};
		printf "%-8s %-26s %5d %9s %9s %9.1f %3d/%-3d %3d/%-3d %3d/%-3d %7s\n",
			($result->{'backend'} // ''), $label, ($result->{'dim'} || 0),
			$result->{'build_s'}, $result->{'query_ms'},
			(($result->{'index_bytes'} || 0) / 1024),
			$o->{'top1'}, $o->{'n'}, $o->{'top3'}, $o->{'n'}, $o->{'top5'}, $o->{'n'}, $o->{'mrr'};
	}
	my @scored = grep { $_->{'ok'} } @{$results};
	return unless @scored;
	print "\nBy query shape:\n";
	foreach my $result (@scored) {
		my $label = ($result->{'model'} // '') eq 'hashed' ? 'hashed' : $result->{'model'};
		print "  $label\n";
		foreach my $group (sort keys %{ $result->{'groups'} }) {
			my $g = $result->{'groups'}{$group};
			printf "    %-12s top1 %2d/%-2d  top3 %2d/%-2d  top5 %2d/%-2d  mrr %s\n",
				$group, $g->{'top1'}, $g->{'n'}, $g->{'top3'}, $g->{'n'},
				$g->{'top5'}, $g->{'n'}, $g->{'mrr'};
		}
	}
	return;
}

if ($self_test) {
	die "bench self-test: the fixture needs 20-25 documents, saw " . scalar(@{$documents}) . "\n"
		unless @{$documents} >= 20 && @{$documents} <= 25;
	die "bench self-test: the fixture needs 30-40 queries, saw " . scalar(@{$queries}) . "\n"
		unless @{$queries} >= 30 && @{$queries} <= 40;
	my %covered;
	$covered{ $_->{'target'} }++ for @{$queries};
	my @uncovered = grep { !$covered{ $_->{'id'} } } @{$documents};
	die "bench self-test: documents with no query: " . join(', ', map { $_->{'id'} } @uncovered) . "\n"
		if @uncovered;

	load_help_domain($root);
	my $path = '/tmp/bench-help-self-test.index.json';
	unlink $path if -e $path;
	my $built = subs::semantic_build({ documents => $documents, dim => $dim, path => $path });
	die "bench self-test: the hashed index did not build: "
		. _clean_error(ref($built) eq 'HASH' ? $built->{'error'} : 'unknown') . "\n"
		unless ref($built) eq 'HASH' && $built->{'ok'};

	# Every fixture query must at least answer without an Ollama call.
	foreach my $query (@{$queries}) {
		my $result = subs::semantic_query($query->{'q'}, { path => $path, limit => $limit });
		die "bench self-test: query failed: $query->{'q'}\n"
			unless ref($result) eq 'HASH' && $result->{'ok'};
	}

	my $known_q = 'keep a copy of everything in case the drive dies';
	my $known_target = 'backup';
	my $probe = subs::semantic_query($known_q, { path => $path, limit => 5 });
	die "bench self-test: the paraphrase query did not run\n"
		unless ref($probe) eq 'HASH' && $probe->{'ok'};
	my $rank = _rank_of($probe->{'matches'} || [], $known_target);
	die "bench self-test: the paraphrase did not rank its target in the top 3 (rank "
		. ($rank || 'none') . ")\n"
		unless $rank >= 1 && $rank <= 3;

	unlink $path;
	print 'self-test ok: ' . scalar(@{$documents}) . ' documents, ' . scalar(@{$queries})
		. ' queries, paraphrase "' . $known_q . '" ranked ' . $known_target . " at $rank\n";
	exit 0;
}

load_help_domain($root);
$ENV{'JAWNOS_OLLAMA_EMBED_URL'} = 'http://127.0.0.1:11434/api/embed'
	unless defined $ENV{'JAWNOS_OLLAMA_EMBED_URL'} && length $ENV{'JAWNOS_OLLAMA_EMBED_URL'};

my @results;
if ($backend eq 'hashed') {
	push @results, run_hashed('/tmp/bench-help-hashed.index.json');
}
else {
	push @results, run_model($_) for @models;
}

my $any_ok = grep { $_->{'ok'} } @results;
if ($json) {
	my %out = (
		ok => ($any_ok ? 1 : 0),
		backend => $backend,
		fixture => $fixture,
		documents => scalar @{$documents},
		queries => scalar @{$queries},
		limit => $limit,
		models => \@results,
	);
	$out{'error'} = 'no run completed' unless $any_ok;
	print JSON::PP->new->canonical->encode(\%out), "\n";
	exit 0;
}

print_table(\@results);
print "\ndone - the live index was not touched.\n";
exit 0;

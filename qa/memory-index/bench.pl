#!/usr/bin/perl

# Read-only side-by-side benchmark for the record-memory index.
#
#   perl qa/memory-index/bench.pl [--root DIR] [--fixture FILE]
#                                 [--models a,b,c] [--backend lexical|ollama]
#                                 [--limit N] [--json] [--self-test] [--help]
#
# This runs the shipped path (lib/JawnOS/Domain/MemoryIndex.pm):
# subs::memory_index_build -> subs::memory_index_query. It builds a temporary
# index under /tmp from the synthetic fixture, then scores every query at its
# expected record uuid for top-1/3/5 and MRR, overall and per query shape.
#
# It never reads the live house database. The query path would normally fetch
# each matched record through db_query; a fixture has no live row, so the bench
# stubs database_grabber to return no handle and relies on the API's
# allow_index_text seam (the same seam a document-list test uses). A real build
# never sets allow_index_text.
#
# --backend lexical is a words-only index with no embedder. It is the self-test
# path and needs no Ollama. --backend ollama embeds the fixture with each named
# model through subs::_semantic_embed. The default endpoint is the local Ollama;
# JAWNOS_OLLAMA_EMBED_URL overrides it. A model that cannot be reached is
# reported as skipped, not as a benchmark failure.
#
# Writes only /tmp/bench-memory-*.db (and its WAL/SHM sidecars).

use strict;
use warnings;
use utf8;

use FindBin;
use Cwd ();
use JSON::PP ();
use Time::HiRes qw(time);

my $SELF_TEST_QUERY  = 'tent pegs head torch thermos and the green groundsheet';
my $SELF_TEST_EXPECT = 'n11';
my $DEFAULT_MODELS   = 'all-minilm,granite-embedding:278m';

my @args = @ARGV;
my $root     = Cwd::abs_path("$FindBin::Bin/../..") || "$FindBin::Bin/../..";
my $fixture  = "$FindBin::Bin/fixture.json";
my $backend  = 'ollama';
my $limit    = 5;
my $json     = 0;
my $self_test = 0;
my $help     = 0;
my @models;

while (@args) {
	my $a = shift @args;
	if ($a eq '--root')      { $root = shift @args; next; }
	if ($a eq '--fixture')   { $fixture = shift @args; next; }
	if ($a eq '--backend')   { $backend = lc(shift @args // ''); next; }
	if ($a eq '--limit')     { $limit = shift @args; next; }
	if ($a eq '--json')      { $json = 1; next; }
	if ($a eq '--self-test') { $self_test = 1; next; }
	if ($a eq '--help' || $a eq '-h') { $help = 1; next; }
	if ($a eq '--models') {
		my $v = shift @args;
		@models = grep { length } split /,/, ($v // '');
		next;
	}
	die "bench: unknown option $a (try --help)\n";
}

$root = Cwd::abs_path($root) || $root;
@models = grep { length } split /,/, $DEFAULT_MODELS unless @models;
$limit = 5 unless defined $limit && $limit =~ /^\d+$/;
$limit = 5 if $limit < 5;
$limit = 20 if $limit > 20;

if ($help) {
	print <<'USAGE';
memory-index bench - side-by-side retrieval on the record-memory index

  perl qa/memory-index/bench.pl [--root DIR] [--fixture FILE]
                                [--models a,b,c] [--backend lexical|ollama]
                                [--limit N] [--json] [--self-test] [--help]

  --root DIR       checkout to run against (default: this script's repo)
  --fixture FILE   synthetic document and query file (default: fixture.json)
  --models LIST    comma-separated Ollama embedding models
                   (default: all-minilm,granite-embedding:278m)
  --backend NAME   lexical (words only, no embedder) or ollama (default)
  --limit N        matches per query, 5..20 (default 5)
  --json           print one JSON object instead of the table
  --self-test      build a lexical index, assert a known top-1 answer, exit
  --help           this text

Reads the local Ollama unless JAWNOS_OLLAMA_EMBED_URL is set. The self-test
never calls Ollama. Writes only /tmp/bench-memory-*.db; never the live index or
the live house database.
USAGE
	exit 0;
}

die "bench: --backend must be lexical or ollama\n"
	unless $backend eq 'lexical' || $backend eq 'ollama';

sub read_json {
	my ($path) = @_;
	open(my $fh, '<', $path) or die "bench: cannot read $path: $!\n";
	local $/;
	my $raw = <$fh>;
	close $fh;
	my $data = eval { JSON::PP->new->utf8->decode($raw) };
	die "bench: $path is not valid JSON: $@\n" unless ref $data eq 'HASH';
	return $data;
}

my $data = read_json($fixture);
my $docs = $data->{'documents'};
my $queries = $data->{'queries'};
die "bench: the fixture must be { documents: [...], queries: [...] }\n"
	unless ref $docs eq 'ARRAY' && ref $queries eq 'ARRAY';
die "bench: the fixture has no documents or queries\n"
	unless @{$docs} && @{$queries};

my %uuid;
foreach my $doc ( @{$docs} ) {
	die "bench: a document is not an object\n" unless ref $doc eq 'HASH';
	foreach my $key (qw(source uuid text)) {
		die "bench: a document has no $key\n"
			unless defined $doc->{$key} && !ref $doc->{$key} && length $doc->{$key};
	}
	die "bench: duplicate document uuid $doc->{'uuid'}\n" if $uuid{ $doc->{'uuid'} }++;
}
foreach my $query ( @{$queries} ) {
	die "bench: a query is not { q, expect, group }\n" unless ref $query eq 'HASH';
	foreach my $key (qw(q expect group)) {
		die "bench: a query has no $key\n"
			unless defined $query->{$key} && !ref $query->{$key} && length $query->{$key};
	}
	die "bench: query targets a missing record: $query->{'expect'}\n"
		unless $uuid{ $query->{'expect'} };
}

# Load the shipped domain layer without starting the application. Starting it
# would dial the live database; the bench only needs the index subs. The
# database_grabber stub keeps every query's live-record lookup empty, so the
# allow_index_text fallback reads the fixture's own excerpt and nothing else.
sub load_runtime {
	my ($dir) = @_;
	chdir $dir or die "bench: cannot chdir to $dir: $!\n";
	unshift @INC, "$dir/lib";
	require JawnOS;
	require 'JawnOS/Domain/Loader.pm';
	require JawnOS::Domain::Key;
	require JawnOS::Domain::Name;
	{
		no warnings qw(redefine once);
		*subs::database_grabber = sub { return (); };
		*subs::suds_grabber = sub { '' };
		# Embedding setup reads a settings row; without a database it would try to
		# mint a uuid and log the miss, and log_writer itself reads settings. A
		# benchmark needs no settings, so answer empty and make logging inert.
		*subs::settings_grabber = sub { return {}; };
		*subs::log_writer = sub { return 0; };
	}
	# Visibility checks touch a place rating that is unset without the live
	# database. It is noise here, so filter that one line and keep every other
	# warning visible.
	$SIG{'__WARN__'} = sub {
		my $message = shift;
		return if $message =~ /Use of uninitialized value \$rating in pattern match/;
		print STDERR $message;
	};
	return 1;
}

sub _round2 {
	my ($value) = @_;
	return 0 + sprintf('%.2f', defined $value ? $value : 0);
}

sub _round3 {
	my ($value) = @_;
	return 0 + sprintf('%.3f', defined $value ? $value : 0);
}

sub _add_score {
	my ($score, $rank) = @_;
	$score->{'n'}++;
	$score->{'top1'}++ if $rank == 1;
	$score->{'top3'}++ if $rank && $rank <= 3;
	$score->{'top5'}++ if $rank && $rank <= 5;
	$score->{'mrr'} += $rank ? 1 / $rank : 0;
	return;
}

sub _finish_score {
	my ($score) = @_;
	my $n = $score->{'n'} || 0;
	return {
		n => 0, top1 => 0, top3 => 0, top5 => 0, mrr => 0,
		top1_pct => 0, top3_pct => 0, top5_pct => 0,
	} unless $n;
	return {
		n        => $n,
		top1     => $score->{'top1'},
		top3     => $score->{'top3'},
		top5     => $score->{'top5'},
		mrr      => _round3($score->{'mrr'} / $n),
		top1_pct => int($score->{'top1'} / $n * 100 + 0.5),
		top3_pct => int($score->{'top3'} / $n * 100 + 0.5),
		top5_pct => int($score->{'top5'} / $n * 100 + 0.5),
	};
}

sub run_entry {
	my ($label, $backend_name, $model, $documents, $query_list, $match_limit) = @_;
	my $slug = $label;
	$slug =~ s/[^A-Za-z0-9]+/_/g;
	my $db = "/tmp/bench-memory-$slug.db";
	unlink $db, "$db-wal", "$db-shm";

	my $display_model = $backend_name eq 'lexical' ? 'lexical' : $model;
	my $entry = {
		label   => $label,
		model   => $display_model,
		backend => $backend_name,
		path    => $db,
		ok      => 0,
	};

	# A cold load is not the model's speed. Warm it once, then time the build.
	if ($backend_name eq 'ollama') {
		my $warm = eval {
			subs::ai_embedding_texts(['warmup'], $model, {
				batch => 1, connect_timeout => 10, request_timeout => 120,
			});
		};
		unless (ref $warm eq 'HASH' && $warm->{'ok'}) {
			$entry->{'skipped'} = 1;
			$entry->{'error'} = 'warmup: '
				. (ref $warm eq 'HASH' ? ($warm->{'error'} // 'failed')
					: ($@ || 'the embedding service is unavailable'));
			return $entry;
		}
	}

	my $build_model = $backend_name eq 'lexical' ? 'all-minilm' : $model;
	my $t0 = time;
	my $build = eval {
		subs::memory_index_build({
			documents        => $documents,
			path             => $db,
			backend          => $backend_name,
			model            => $build_model,
			source_watermark => 1,
			batch            => 32,
			request_timeout  => 300,
		});
	};
	my $build_s = time - $t0;
	unless (ref $build eq 'HASH' && $build->{'ok'}) {
		$entry->{'skipped'} = 1;
		$entry->{'error'} = 'build: '
			. (ref $build eq 'HASH' ? ($build->{'error'} // 'build failed')
				: ($@ || 'build failed'));
		$entry->{'build_s'} = _round2($build_s);
		return $entry;
	}

	my $overall = { n => 0, top1 => 0, top3 => 0, top5 => 0, mrr => 0 };
	my %group_tally;
	my @misses;
	my $query_start = time;
	foreach my $query ( @{$query_list} ) {
		my $text   = $query->{'q'};
		my $expect = $query->{'expect'};
		my $group  = $query->{'group'};
		my $result = eval {
			subs::memory_index_query($text, {
				path             => $db,
				backend          => $backend_name,
				allow_index_text => 1,
				limit            => $match_limit,
			});
		};
		my $query_error = '';
		$query_error = $@ if $@;
		my @matches = ref $result eq 'HASH' && ref $result->{'matches'} eq 'ARRAY'
			? @{ $result->{'matches'} } : ();
		$query_error = $result->{'error'} // ''
			if !length $query_error && ref $result eq 'HASH' && defined $result->{'error'};
		my @got = map { ref $_ eq 'HASH' ? ($_->{'uuid'} // '') : '' } @matches;
		my $rank = 0;
		for my $i ( 0 .. $#got ) {
			if ($got[$i] eq $expect) { $rank = $i + 1; last; }
		}
		_add_score($overall, $rank);
		$group_tally{$group} ||= { n => 0, top1 => 0, top3 => 0, top5 => 0, mrr => 0 };
		_add_score($group_tally{$group}, $rank);
		push @misses, {
			q      => $text,
			expect => $expect,
			group  => $group,
			rank   => $rank,
			got    => \@got,
			error  => $query_error,
		} if $rank != 1;
	}
	my $query_total = time - $query_start;

	my %groups = map { $_ => _finish_score($group_tally{$_}) } sort keys %group_tally;
	$entry->{'ok'}        = 1;
	$entry->{'dim'}       = 0 + ($build->{'dim'} // 0);
	$entry->{'chunks'}    = 0 + ($build->{'count'} // 0);
	$entry->{'build_s'}   = _round2($build_s);
	$entry->{'query_ms'}  = _round2(@{$query_list} ? $query_total * 1000 / @{$query_list} : 0);
	$entry->{'overall'}   = _finish_score($overall);
	$entry->{'groups'}    = \%groups;
	$entry->{'misses'}    = \@misses;
	return $entry;
}

if ($self_test) {
	die "bench: the self-test expects document $SELF_TEST_EXPECT in the fixture\n"
		unless $uuid{$SELF_TEST_EXPECT};
	load_runtime($root);
	my $db = '/tmp/bench-memory-selftest.db';
	unlink $db, "$db-wal", "$db-shm";
	my $build = eval {
		subs::memory_index_build({
			documents        => $docs,
			path             => $db,
			backend          => 'lexical',
			model            => 'all-minilm',
			source_watermark => 1,
		});
	};
	my $reason = '';
	if (ref $build eq 'HASH' && $build->{'ok'}) {
		my $result = eval {
			subs::memory_index_query($SELF_TEST_QUERY, {
				path             => $db,
				backend          => 'lexical',
				allow_index_text => 1,
				limit            => 5,
			});
		};
		my @matches = ref $result eq 'HASH' && ref $result->{'matches'} eq 'ARRAY'
			? @{ $result->{'matches'} } : ();
		my $top = $matches[0];
		if (ref $result eq 'HASH' && $result->{'ok'}
			&& ref $top eq 'HASH' && ($top->{'uuid'} // '') eq $SELF_TEST_EXPECT) {
			print "self-test ok\n";
			exit 0;
		}
		$reason = $top
			? 'expected ' . $SELF_TEST_EXPECT . ' at rank 1, got ' . ($top->{'uuid'} // 'a record with no uuid')
			: 'the query returned no matches';
		$reason .= ' (' . ($result->{'error'} // '') . ')'
			if ref $result eq 'HASH' && length($result->{'error'} // '');
	}
	else {
		$reason = ref $build eq 'HASH'
			? ($build->{'error'} // 'build failed')
			: ($@ || 'build failed');
	}
	print STDERR "self-test failed: $reason\n";
	exit 1;
}

load_runtime($root);

# The bench targets the local daemon by default. An operator who wants another
# embedder sets the same override the rest of the house reads.
if ($backend eq 'ollama') {
	$ENV{'JAWNOS_OLLAMA_EMBED_URL'} = 'http://127.0.0.1:11434/api/embed'
		unless defined $ENV{'JAWNOS_OLLAMA_EMBED_URL'}
			&& length $ENV{'JAWNOS_OLLAMA_EMBED_URL'};
}

my @entries;
if ($backend eq 'lexical') {
	push @entries, run_entry('lexical', 'lexical', 'lexical', $docs, $queries, $limit);
}
else {
	foreach my $model ( @models ) {
		push @entries, run_entry($model, 'ollama', $model, $docs, $queries, $limit);
	}
}

if ($json) {
	print JSON::PP->new->canonical->encode({
		ok        => 1,
		fixture   => $fixture,
		backend   => $backend,
		documents => scalar @{$docs},
		queries   => scalar @{$queries},
		limit     => $limit,
		models    => \@entries,
	}), "\n";
	exit 0;
}

print 'Memory index retrieval - ' . scalar(@{$docs}) . ' records, '
	. scalar(@{$queries}) . " queries\n";
print 'Backend: ' . $backend
	. ($backend eq 'ollama' ? ' (' . join(', ', @models) . ')' : '') . "\n";
print "Synthetic fixture only. Writes /tmp/bench-memory-*.db; never the live index or database.\n\n";

printf "%-30s %4s %6s %7s %8s %8s %8s %8s %6s\n",
	'model', 'dim', 'chunks', 'build s', 'query ms', 'top1', 'top3', 'top5', 'mrr';
foreach my $entry ( @entries ) {
	if (!$entry->{'ok'}) {
		printf "%-30s  skipped: %s\n", $entry->{'label'}, ($entry->{'error'} // 'unavailable');
		next;
	}
	my $o = $entry->{'overall'};
	printf "%-30s %4d %6d %7.2f %8.2f %3d/%-3d %3d/%-3d %3d/%-3d %6.3f\n",
		$entry->{'label'}, $entry->{'dim'}, $entry->{'chunks'},
		$entry->{'build_s'}, $entry->{'query_ms'},
		$o->{'top1'}, $o->{'n'}, $o->{'top3'}, $o->{'n'},
		$o->{'top5'}, $o->{'n'}, $o->{'mrr'};
}

print "\nBy query shape:\n";
foreach my $entry ( @entries ) {
	next unless $entry->{'ok'};
	print '  ' . $entry->{'label'} . "\n";
	foreach my $group ( sort keys %{ $entry->{'groups'} } ) {
		my $g = $entry->{'groups'}->{$group};
		printf "    %-12s top1 %2d/%-2d  top3 %2d/%-2d  top5 %2d/%-2d  mrr %.3f\n",
			$group, $g->{'top1'}, $g->{'n'}, $g->{'top3'}, $g->{'n'},
			$g->{'top5'}, $g->{'n'}, $g->{'mrr'};
	}
}

print "\ndone - nothing written outside /tmp/bench-memory-*.db.\n";
exit 0;

package subs;

# Semantic.pm - a local vector index over the help catalogue.
#
# The lexical matcher in VoiceFunnel.pm is precise when the person's words
# overlap a topic, and silent when they paraphrase. This module is the fallback
# the audit called for: every help topic becomes a weighted bag of words, hashed
# into a fixed-width vector, and a query is ranked by cosine. It is classic
# vector-space retrieval, not a neural embdding: no model call, no network, and
# a deterministic index. The backend is PDL when it is installed (a matrix
# product) and pure Perl otherwise, so the house still works on a machine with
# no PDL.
#
# The index is machine-local and derived: run/ semantic_index.json, rebuilt by
# scripts/semantic_index.pl --build (or --if-stale). It never syncs, and it is
# rebuilt when the catalogue's own text changes. The vector width and the
# hashing are part of the index's version, so an old file is ignored rather
# than read with the wrong meaning.

use strict;
use warnings;
use utf8;
use feature 'signatures';
no warnings 'experimental::signatures';
no warnings 'experimental::args_array_with_signatures';
no warnings 'uninitialized';

use Digest::SHA qw(sha256_hex);
use File::Path ();
use File::Slurp qw(read_file);
use Mojo::JSON qw(encode_json decode_json);

our $SEMANTIC_VERSION = 1;
our $SEMANTIC_DIM = 512;
our $SEMANTIC_THRESHOLD = 0.08;
our $SEMANTIC_MARGIN = 0.01;
our $HAVE_PDL;
our $PDL_CHECKED = 0;
our %SEMANTIC_CACHE;

# The everyday word a person says for a money action, mapped to the word the
# Accounting topic uses. The catalogue's own synonym map is in VoiceFunnel.pm;
# this one only has to bridge the ledger verbs a paraphrase uses.
my %SEMANTIC_SYNONYM = (
	sold => 'sale', sell => 'sale', selling => 'sale', sells => 'sale',
	bought => 'purchase', buy => 'purchase', buying => 'purchase', buys => 'purchase',
	paid => 'pay', pays => 'pay', paying => 'pay', payment => 'pay',
	spent => 'spend', spends => 'spend', spending => 'spend',
	earned => 'income', earn => 'income', earning => 'income', earns => 'income',
	received => 'income', receive => 'income', receives => 'income',
	cost => 'expense', costs => 'expense', costing => 'expense',
	laptop => 'device', phone => 'device', tablet => 'device',
	bill => 'payable', bills => 'payable', invoice => 'payable', invoices => 'payable',
);

# Whether PDL is available. Checked once, never fatal: the pure-Perl loop below
# is the fallback and returns the same ranking.
sub semantic_pdl_available {
	return $HAVE_PDL ? 1 : 0 if $PDL_CHECKED;
	$PDL_CHECKED = 1;
	$HAVE_PDL = eval { require PDL; require PDL::Core; 1 } ? 1 : 0;
	return $HAVE_PDL ? 1 : 0;
}

sub semantic_backend { return &semantic_pdl_available() ? 'pdl' : 'pure' }

# The machine-local index. JAWNOS_SEMANTIC_INDEX points a test or a one-off run
# at another file; otherwise it lives beside the tree's other runtime files.
sub semantic_index_path {
	my ($path) = @_;
	return $path if defined $path && length $path;
	return $ENV{'JAWNOS_SEMANTIC_INDEX'}
		if defined $ENV{'JAWNOS_SEMANTIC_INDEX'} && length $ENV{'JAWNOS_SEMANTIC_INDEX'};
	my $dir = eval { &runtime_dir() } || '';
	$dir = '.' unless length $dir;
	return $dir . '/semantic_index.json';
}

# A word's stem: the crude suffix strip that lets "sales" find "sale" and
# "taxes" find "tax". It is deliberately small; the synonym map above carries
# the irregular verbs.
sub _semantic_stem {
	my ($word) = @_;
	return $word if length($word) <= 4;
	my $s = $word;
	$s =~ s/ies$/y/;
	$s =~ s/(?:ingly|edly|ing|ed|es|s|ly)$//;
	return $s;
}

# The tokens of a query or a document, with synonyms and stems added. The
# catalogue's own stop list and length rule come from voice_funnel_words.
sub semantic_tokens {
	my ($text) = @_;
	my $set = eval { &voice_funnel_words($text) } || {};
	$set = {} unless ref $set eq 'HASH';
	my %out = %$set;
	foreach my $word (keys %out) {
		my $syn = $SEMANTIC_SYNONYM{$word} // '';
		$out{$syn} = 1 if length $syn;
		my $stem = &_semantic_stem($word);
		$out{$stem} = 1 if length($stem) && $stem ne $word;
	}
	return \%out;
}

# FNV-1a: a stable 32-bit feature index. The same word maps to the same slot
# here and in every later run, so an old index is comparable.
sub _semantic_hash {
	my ($word) = @_;
	my $h = 2166136261;
	foreach my $byte (unpack('C*', "$word")) {
		$h ^= $byte;
		$h = ($h * 16777619) & 0xFFFFFFFF;
	}
	return $h;
}

sub _semantic_normalize {
	my ($vector) = @_;
	my $sum = 0;
	$sum += $_ * $_ for @{$vector};
	return if $sum <= 0;
	my $norm = sqrt($sum);
	$_ /= $norm for @{$vector};
	return;
}

# One document's weighted tokens. The title weighs most, then the summary and
# aliases, then the body, so a page about Music is not outranked by a passing
# mention of music in a long article.
sub _semantic_doc_tokens {
	my ($doc) = @_;
	$doc = {} unless ref $doc eq 'HASH';
	if (ref $doc->{'tokens'} eq 'HASH') {
		my %expanded;
		foreach my $word (keys %{ $doc->{'tokens'} }) {
			my $weight = $doc->{'tokens'}{$word} || 1;
			$expanded{$word} += $weight;
			my $syn = $SEMANTIC_SYNONYM{$word} // '';
			$expanded{$syn} += $weight if length $syn;
			my $stem = &_semantic_stem($word);
			$expanded{$stem} += $weight if length($stem) && $stem ne $word;
		}
		return \%expanded;
	}
	my $set = &semantic_tokens($doc->{'text'} // '');
	return { map { $_ => 1 } keys %{$set} };
}

# The help catalogue as documents. voice_funnel_catalog() carries the title,
# summary and body word sets, so the index is built from the same text the
# lexical matcher reads; no second copy of the help prose has to be maintained.
sub semantic_documents {
	my @docs;
	my $catalog = eval { &voice_funnel_catalog() } || [];
	foreach my $entry (@{$catalog}) {
		next unless ref $entry eq 'HASH';
		my $id = $entry->{'id'} // '';
		next unless length $id;
		my %tokens;
		$tokens{$_} += 3 for keys %{ $entry->{'title_words'} || {} };
		$tokens{$_} += 2 for keys %{ $entry->{'summary_words'} || {} };
		$tokens{$_} += 1 for keys %{ $entry->{'body_words'} || {} };
		foreach my $alias (@{ $entry->{'aliases'} || [] }) {
			my $words = &semantic_tokens($alias);
			$tokens{$_} += 2 for keys %{$words};
		}
		next unless %tokens;
		push @docs, {
			id => $id,
			app => ($entry->{'app'} // ''),
			title => ($entry->{'title'} // $id),
			tokens => \%tokens,
		};
	}
	return \@docs;
}

# A hash of the documents' own words. The index carries it, so --if-stale can
# tell whether the catalogue changed since the vectors were built.
sub semantic_source_hash {
	my ($documents) = @_;
	$documents = &semantic_documents() unless ref $documents eq 'ARRAY';
	my @parts;
	foreach my $doc (@{$documents}) {
		next unless ref $doc eq 'HASH';
		my $tokens = &_semantic_doc_tokens($doc);
		push @parts, join("\x1e",
			$doc->{'id'} // '', $doc->{'app'} // '', $doc->{'title'} // '',
			join(',', sort keys %{$tokens}),
		);
	}
	return sha256_hex(join("\x1f", @parts));
}

# Build the index from the catalogue (or an explicit document list for a test).
# The document frequency is read once, then each vector is weighted and
# normalized; the result is written atomically to the machine-local path.
sub semantic_build {
	my ($opts) = @_;
	$opts = {} unless ref $opts eq 'HASH';
	my $docs = ref $opts->{'documents'} eq 'ARRAY' ? $opts->{'documents'} : &semantic_documents();
	return { ok => 0, error => 'no documents to index' } unless @{$docs};
	my $dim = int($opts->{'dim'} // $SEMANTIC_DIM);
	$dim = 64 if $dim < 64;
	$dim = 4096 if $dim > 4096;
	my @df = (0) x $dim;
	my @token_sets;
	foreach my $doc (@{$docs}) {
		my $tokens = &_semantic_doc_tokens($doc);
		my %features;
		$features{ &_semantic_hash($_) % $dim } = 1 for keys %{$tokens};
		$df[$_]++ for keys %features;
		push @token_sets, $tokens;
	}
	my $n = scalar @{$docs};
	my @idf = map { log(($n + 1) / ($_ + 1)) + 1 } @df;
	my @rows;
	for my $i (0 .. $#{$docs}) {
		my $tokens = $token_sets[$i];
		my @vector = (0) x $dim;
		foreach my $word (keys %{$tokens}) {
			my $slot = &_semantic_hash($word) % $dim;
			$vector[$slot] += (1 + log($tokens->{$word})) * $idf[$slot];
		}
		&_semantic_normalize(\@vector);
		push @rows, {
			id => ($docs->[$i]{'id'} // ''),
			app => ($docs->[$i]{'app'} // ''),
			title => ($docs->[$i]{'title'} // ''),
			vector => \@vector,
		};
	}
	my $path = &semantic_index_path($opts->{'path'});
	my $index = {
		version => $SEMANTIC_VERSION,
		dim => $dim,
		backend => 'hashed',
		pdl => (&semantic_pdl_available() ? 1 : 0),
		source_hash => &semantic_source_hash($docs),
		built_at => int(time() * 1000),
		idf => \@idf,
		docs => \@rows,
	};
	my $json = encode_json($index);
	my $dir = $path;
	$dir =~ s{/[^/]*\z}{};
	File::Path::make_path($dir) if length($dir) && !-d $dir;
	my $tmp = $path . '.tmp.' . $$;
	open(my $fh, '>:raw', $tmp) or return { ok => 0, error => "cannot write $tmp: $!" };
	print {$fh} $json or do { close $fh; unlink $tmp; return { ok => 0, error => "cannot write $tmp: $!" }; };
	close($fh) or return { ok => 0, error => "cannot close $tmp: $!" };
	unless (rename($tmp, $path)) {
		my $err = $!;
		unlink $tmp;
		return { ok => 0, error => "cannot replace $path: $err" };
	}
	delete $SEMANTIC_CACHE{$path};
	return {
		ok => 1,
		path => $path,
		dim => $dim,
		count => scalar @rows,
		backend => 'hashed',
		pdl => (&semantic_pdl_available() ? 1 : 0),
		source_hash => $index->{'source_hash'},
		bytes => length($json),
	};
}

# Load the index, memoized by path and mtime. A missing or stale-version file is
# not an error: the caller simply has no semantic fallback until a build runs.
sub semantic_load {
	my ($path) = @_;
	my $file = &semantic_index_path($path);
	my @stat = stat($file);
	my $mtime = $stat[9] // 0;
	my $cached = $SEMANTIC_CACHE{$file};
	return $cached->{'index'} if $cached && $cached->{'mtime'} == $mtime;
	return undef unless -f $file;
	my $raw = eval { read_file($file) };
	return undef unless defined $raw && length $raw;
	my $index = eval { decode_json($raw) };
	return undef unless ref $index eq 'HASH';
	return undef unless ($index->{'version'} // 0) == $SEMANTIC_VERSION;
	return undef unless ref $index->{'docs'} eq 'ARRAY' && @{ $index->{'docs'} };
	$SEMANTIC_CACHE{$file} = { mtime => $mtime, index => $index };
	return $index;
}

# Rank the documents against a query. PDL does the matrix product when it is
# installed; the pure-Perl loop is the same arithmetic and the same ranking.
sub semantic_query {
	my ($text, $opts) = @_;
	$opts = {} unless ref $opts eq 'HASH';
	my $index = ref $opts->{'index'} eq 'HASH' ? $opts->{'index'} : &semantic_load($opts->{'path'});
	return { ok => 0, error => 'no semantic index' } unless ref $index eq 'HASH';
	my $dim = int($index->{'dim'} // 0);
	return { ok => 0, error => 'the semantic index has no width' } unless $dim > 0;
	my $tokens = &semantic_tokens($text);
	my $idf = ref $index->{'idf'} eq 'ARRAY' ? $index->{'idf'} : [];
	my @query = (0) x $dim;
	foreach my $word (keys %{$tokens}) {
		my $slot = &_semantic_hash($word) % $dim;
		$query[$slot] += (defined $idf->[$slot] ? $idf->[$slot] : 1);
	}
	&_semantic_normalize(\@query);
	my @scores;
	my $backend = 'pure';
	my $want = lc($opts->{'backend'} // '');
	if (($want eq '' || $want eq 'pdl') && &semantic_pdl_available()) {
		$backend = eval {
			my $matrix = PDL::Core::pdl([ map { $_->{'vector'} } @{ $index->{'docs'} } ]);
			my $vector = PDL::Core::pdl(\@query);
			@scores = ($matrix x $vector)->list;
			'pdl';
		} || 'pure';
	}
	unless (@scores == @{ $index->{'docs'} }) {
		@scores = ();
		foreach my $doc (@{ $index->{'docs'} }) {
			my $vector = ref $doc->{'vector'} eq 'ARRAY' ? $doc->{'vector'} : [];
			my $sum = 0;
			my $limit = @query < @{$vector} ? @query : @{$vector};
			for my $i (0 .. $limit - 1) { $sum += $vector->[$i] * $query[$i]; }
			push @scores, $sum;
		}
		$backend = 'pure';
	}
	my @rows;
	for my $i (0 .. $#scores) {
		my $doc = $index->{'docs'}[$i] || {};
		push @rows, {
			id => ($doc->{'id'} // ''),
			app => ($doc->{'app'} // ''),
			title => ($doc->{'title'} // ''),
			score => $scores[$i] + 0,
		};
	}
	@rows = sort { $b->{'score'} <=> $a->{'score'} || $a->{'id'} cmp $b->{'id'} } @rows;
	my $limit = int($opts->{'limit'} // 5);
	$limit = 1 if $limit < 1;
	@rows = @rows[0 .. $limit - 1] if @rows > $limit;
	return { ok => 1, backend => $backend, dim => $dim, matches => \@rows };
}

# The scope the Guide and the voice should use, when the lexical matcher had
# nothing (or a tie). A weak top, or two scores too close to call, is not a
# scope: the caller keeps its old answer.
sub semantic_scope {
	my ($text, $opts) = @_;
	$opts = {} unless ref $opts eq 'HASH';
	my $query = &semantic_query($text, { %{$opts}, limit => 3 });
	return { ok => 0 } unless $query->{'ok'} && ref $query->{'matches'} eq 'ARRAY' && @{ $query->{'matches'} };
	my $top = $query->{'matches'}[0];
	my $second = $query->{'matches'}[1]{'score'} // 0;
	my $threshold = defined $opts->{'threshold'} ? $opts->{'threshold'} : $SEMANTIC_THRESHOLD;
	my $margin = defined $opts->{'margin'} ? $opts->{'margin'} : $SEMANTIC_MARGIN;
	return { ok => 0, matches => $query->{'matches'} } if $top->{'score'} < $threshold;
	return { ok => 0, matches => $query->{'matches'}, ambiguous => 1 }
		if $top->{'score'} - $second < $margin;
	my $scope = eval {
		&voice_funnel_scope_for($top->{'id'}, { score => $top->{'score'}, why => 'semantic' })
	};
	return { ok => 0, matches => $query->{'matches'} }
		unless ref $scope eq 'HASH' && $scope->{'ok'};
	$scope->{'semantic'} = {
		backend => $query->{'backend'},
		score => $top->{'score'},
		id => $top->{'id'},
	};
	return $scope;
}

# True when the index is missing or its source hash no longer matches the
# catalogue. The CLI's --if-stale uses this; a hot Guide turn never builds.
sub semantic_index_stale {
	my ($opts) = @_;
	$opts = {} unless ref $opts eq 'HASH';
	my $index = &semantic_load($opts->{'path'});
	return 1 unless ref $index eq 'HASH';
	my $want = &semantic_source_hash();
	return (($index->{'source_hash'} // '') ne $want) ? 1 : 0;
}

1;

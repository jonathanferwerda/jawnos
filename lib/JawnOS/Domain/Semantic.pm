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

# Version 3 added action_kind; version 4 keeps raw local text with no
# index-side privacy filter, so an older filtered file is ignored and rebuilt.
our $SEMANTIC_VERSION = 4;
our $SEMANTIC_DIM = 512;
our $SEMANTIC_THRESHOLD = 0.04;
our $SEMANTIC_MARGIN = 0.005;
# The learned layer: successful guide_turn rows become extra documents, so a
# phrase the person actually used and that worked ranks toward its action. The
# window and the cap keep the index bounded; the weight keeps one learned turn
# from outranking the help page it belongs to.
our $SEMANTIC_LEARNED_DAYS = 90;
our $SEMANTIC_LEARNED_LIMIT = 400;
our $SEMANTIC_LEARNED_WEIGHT = 0.6;
# A write-intent query should reach the write action, not only the app's help
# topic: the word bag tends to favour a read action's name ("sales_today" for a
# sale, "biggest_expense" for an expense). A modest bonus for a matching write
# action lets it clear its own app's topic. Read actions are never boosted.
our $SEMANTIC_ACTION_WRITE_BONUS = 1.25;
our $HAVE_PDL;
our $PDL_CHECKED = 0;
our %SEMANTIC_CACHE;
our $SEMANTIC_EMBED_FAIL_UNTIL = 0;
our $SEMANTIC_EMBED_FAIL_TTL = 60;
# A query's ranking is deterministic against one index file. A short per-process
# memo lets the scope, the prompt hint and the semantic shadow in one turn share
# one embedding and one ranking instead of asking the embedder three times.
# Entries keep the full ranking (not the caller's limit), so a scope asking for
# 24 rows and a candidate list asking for 8 pay for one query. Each caller gets
# fresh row hashes, because semantic_scope adjusts scores in place.
our %SEMANTIC_QUERY_CACHE;
my @SEMANTIC_QUERY_CACHE_ORDER;
our $SEMANTIC_QUERY_CACHE_MAX = 32;
our $SEMANTIC_QUERY_CACHE_TTL = 60;
# Signed hashing is hash_version 2; an older hashed index keeps answering with
# its own version until the next rebuild, so a model index is not re-embedded.
our $SEMANTIC_HASH_VERSION = 2;
# Tokenising every help topic, action and health term is the expensive part of
# a catalogue rebuild or a stale check; memoise each text's token set.
our %SEMANTIC_TOKENS_CACHE;
my @SEMANTIC_TOKENS_CACHE_ORDER;
our $SEMANTIC_TOKENS_CACHE_MAX = 1024;
# A turn can embed the same question for the scope, the rerank and a learned
# hint; cache vectors per model and text so only a new text reaches the model.
our %SEMANTIC_EMBED_CACHE;
my @SEMANTIC_EMBED_CACHE_ORDER;
our $SEMANTIC_EMBED_CACHE_MAX = 256;
our $SEMANTIC_EMBED_CACHE_TTL = 600;
# The catalogue documents are derived from help topics, app actions and the
# health vocabulary, none of which change inside a running process.
our %SEMANTIC_DOCS_MEMO;

sub _semantic_query_cache_clear {
	%SEMANTIC_QUERY_CACHE = ();
	@SEMANTIC_QUERY_CACHE_ORDER = ();
	return 1;
}

sub _semantic_embed_cache_clear {
	%SEMANTIC_EMBED_CACHE = ();
	@SEMANTIC_EMBED_CACHE_ORDER = ();
	return 1;
}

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
	$HAVE_PDL = eval { require PDL; PDL->import; 1 } ? 1 : 0;
	return $HAVE_PDL ? 1 : 0;
}

sub semantic_backend { return &semantic_pdl_available() ? 'pdl' : 'pure' }

# The app-action registry is assembled by perl/gb/14 after the app-action parts.
# The Guide and the manager load those parts, but scripts/semantic_index.pl
# requires only the tools part, so its generated data can be absent. Load the
# same loader once, harmlessly, when the registry is empty.
sub _semantic_registry_ensure {
	return if @gb::app_actions;
	eval { require './perl/gb/14_app_actions_registry.pl' };
	return;
}

# The read/write kind of a declared action, from the registry. A learned action
# whose do is no longer declared has no kind; the caller treats it as a write.
sub _semantic_action_kind {
	my ($app, $do) = @_;
	return '' unless defined $app && length $app && defined $do && length $do;
	&_semantic_registry_ensure();
	foreach my $act (@gb::app_actions) {
		next unless ref $act eq 'HASH';
		next unless ($act->{'app'} // '') eq $app && ($act->{'do'} // '') eq $do;
		return (($act->{'kind'} // '') eq 'write') ? 'write' : 'read';
	}
	return '';
}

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

# The index is machine-local, so its documents and queries stay raw: the
# outbound privacy filter belongs to the embedding wire (ai_embedding_texts),
# which filters document and query text alike when the endpoint is remote.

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
	$text = '' unless defined $text;
	my $cacheable = length($text) <= 8000 ? 1 : 0;
	if ($cacheable) {
		my $hit = $SEMANTIC_TOKENS_CACHE{$text};
		return $hit if ref $hit eq 'HASH';
	}
	my $set = eval { &voice_funnel_words($text) } || {};
	$set = {} unless ref $set eq 'HASH';
	my %out = %$set;
	my $vsyn = eval { &voice_funnel_synonyms() } || {};
	foreach my $word (keys %out) {
		my $syn = $SEMANTIC_SYNONYM{$word} // '';
		$out{$syn} = 1 if length $syn;
		my $vs = ref $vsyn eq 'HASH' ? ($vsyn->{$word} // '') : '';
		$out{$vs} = 1 if length $vs;
		my $stem = &_semantic_stem($word);
		$out{$stem} = 1 if length($stem) && $stem ne $word;
	}
	if ($cacheable) {
		$SEMANTIC_TOKENS_CACHE{$text} = \%out;
		push @SEMANTIC_TOKENS_CACHE_ORDER, $text;
		while (@SEMANTIC_TOKENS_CACHE_ORDER > $SEMANTIC_TOKENS_CACHE_MAX) {
			my $old = shift @SEMANTIC_TOKENS_CACHE_ORDER;
			delete $SEMANTIC_TOKENS_CACHE{$old} if defined $old;
		}
	}
	return \%out;
}

# A bounded edit-distance check for a typo against the index vocabulary.
sub _semantic_edit_within {
	my ($a, $b, $max) = @_;
	my ($la, $lb) = (length($a), length($b));
	return 0 if abs($la - $lb) > $max;
	my @prev = (0 .. $lb);
	for my $i (1 .. $la) {
		my $ca = substr($a, $i - 1, 1);
		my @cur = ($i);
		my $best = $i;
		for my $j (1 .. $lb) {
			my $cost = $ca eq substr($b, $j - 1, 1) ? 0 : 1;
			my $v = $prev[$j] + 1;
			my $ins = $cur[$j - 1] + 1;
			my $sub = $prev[$j - 1] + $cost;
			$v = $ins if $ins < $v;
			$v = $sub if $sub < $v;
			$cur[$j] = $v;
			$best = $v if $v < $best;
		}
		return 0 if $best > $max;
		@prev = @cur;
	}
	return $prev[$lb] <= $max ? 1 : 0;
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

sub _semantic_dot {
	my ($a, $b) = @_;
	my $sum = 0;
	my $limit = @{$a} < @{$b} ? @{$a} : @{$b};
	for my $i (0 .. $limit - 1) { $sum += $a->[$i] * $b->[$i]; }
	return $sum;
}

# The hashed score is linear: 0.65*(head.q) + 0.35*(body.q) equals
# (0.65*head + 0.35*body).q. Cache the combined vector once per loaded document
# so a query dots one vector instead of two (and PDL builds one matrix, not two).
sub _semantic_combined_vector {
	my ($doc, $dim) = @_;
	return [] unless ref $doc eq 'HASH';
	my $cached = $doc->{'__combined'};
	return $cached if ref $cached eq 'ARRAY';
	my $head = ref $doc->{'head'} eq 'ARRAY' ? $doc->{'head'} : [];
	my $body = ref $doc->{'body'} eq 'ARRAY' ? $doc->{'body'} : [];
	my $n = @{$head} > @{$body} ? scalar @{$head} : scalar @{$body};
	$n = int($dim) if defined $dim && $dim > $n;
	my @v = (0) x $n;
	for my $i (0 .. $n - 1) {
		$v[$i] = 0.65 * ($head->[$i] // 0) + 0.35 * ($body->[$i] // 0);
	}
	$doc->{'__combined'} = \@v;
	return \@v;
}

# Signed feature hashing (hash_version 2): the sign comes from an independent
# hash of the word, so two words colliding in one slot tend to cancel instead
# of always reinforcing. The expected inner product stays unbiased.
sub _semantic_hash_sign {
	my ($word) = @_;
	return (&_semantic_hash("sign\x1f$word") & 1) ? -1 : 1;
}

# Expand synonyms and stems once, for a query or a document. The catalogue's
# own stop list and length rule come from voice_funnel_words.
sub _semantic_expand {
	my ($tokens) = @_;
	my %out;
	foreach my $word (keys %{ ref $tokens eq 'HASH' ? $tokens : {} }) {
		my $weight = $tokens->{$word} || 1;
		$out{$word} += $weight;
		my $syn = $SEMANTIC_SYNONYM{$word} // '';
		$out{$syn} += $weight if length $syn;
		my $stem = &_semantic_stem($word);
		$out{$stem} += $weight if length($stem) && $stem ne $word;
	}
	return \%out;
}

# A document has two fields. The head is the title, summary and taught aliases;
# the body is the prose, steps and prompt. They are scored separately, so a
# long page's passing mention of a word cannot outrank the page whose own title
# is that word, while a specific word deep in the body still finds its page.
sub _semantic_doc_fields {
	my ($doc) = @_;
	$doc = {} unless ref $doc eq 'HASH';
	my %head;
	my %body;
	if (ref $doc->{'head'} eq 'HASH' || ref $doc->{'body'} eq 'HASH') {
		$head{$_} += ($doc->{'head'}{$_} || 1) for keys %{ ref $doc->{'head'} eq 'HASH' ? $doc->{'head'} : {} };
		$body{$_} += ($doc->{'body'}{$_} || 1) for keys %{ ref $doc->{'body'} eq 'HASH' ? $doc->{'body'} : {} };
	}
	elsif (ref $doc->{'tokens'} eq 'HASH') {
		$body{$_} += ($doc->{'tokens'}{$_} || 1) for keys %{ $doc->{'tokens'} };
	}
	else {
		$body{$_} += 1 for keys %{ &semantic_tokens($doc->{'text'} // '') };
	}
	unless (%head) {
		$head{$_} += 1 for keys %{ &semantic_tokens($doc->{'title'} // '') };
	}
	return (&_semantic_expand(\%head), &_semantic_expand(\%body));
}

# The help catalogue as documents. The catalogue's own body_words keep only the
# first three paragraphs so a generic word in a long page cannot dominate the
# lexical score; the semantic index can afford the whole page, and the title and
# summary weights keep a page's own subject ahead of a passing mention. It is
# the same help topic the lexical matcher reads, never a second copy.
sub semantic_documents {
	&_semantic_registry_ensure();
	my $catalog = eval { &voice_funnel_catalog() } || [];
	my @sig = (
		scalar @{$catalog}, scalar @gb::app_actions,
		(scalar(keys %help::topic) // 0),
		map {
			ref $_ eq 'HASH'
				? (($_->{'id'} // '') . "\x1c" . ($_->{'title'} // '')
					. "\x1c" . ($_->{'summary'} // '')
					. "\x1c" . join(',', @{ ref $_->{'aliases'} eq 'ARRAY' ? $_->{'aliases'} : [] }))
				: ''
		} @{$catalog},
		map { ref $_ eq 'HASH' ? (($_->{'app'} // '') . '/' . ($_->{'do'} // '')) : '' } @gb::app_actions,
	);
	my $sig = join("\x1d", @sig);
	if (%SEMANTIC_DOCS_MEMO
		&& ($SEMANTIC_DOCS_MEMO{'sig'} // '') eq $sig
		&& ref $SEMANTIC_DOCS_MEMO{'docs'} eq 'ARRAY') {
		return $SEMANTIC_DOCS_MEMO{'docs'};
	}
	my @docs;
	foreach my $entry (@{$catalog}) {
		next unless ref $entry eq 'HASH';
		my $id = $entry->{'id'} // '';
		next unless length $id;
		my $topic = eval { help::get($id) };
		$topic = {} unless ref $topic eq 'HASH';
		my $title = $topic->{'title'} // $entry->{'title'} // $id;
		my $summary = $topic->{'summary'} // $entry->{'summary'} // '';
		my @aliases = grep { defined && !ref } @{ $entry->{'aliases'} || [] };
		my @parts = grep { defined && !ref && length }
			(@{ $topic->{'body'} || [] }, @{ $topic->{'steps'} || [] }, ($topic->{'prompt'} // ''));
		my %head;
		$head{$_} += 1 for keys %{ &semantic_tokens($title) };
		$head{$_} += 1 for keys %{ &semantic_tokens($summary) };
		foreach my $alias (@aliases) {
			$head{$_} += 2 for keys %{ &semantic_tokens($alias) };
		}
		my %body;
		foreach my $part (@parts) {
			$body{$_} += 1 for keys %{ &semantic_tokens($part) };
		}
		next unless %head || %body;
		# The model backend embeds this whole text (it does not keep the
		# hashed backend's head/body split), and the build truncates at 4000
		# characters. Put the head first, twice: the title, summary and
		# declared aliases are the words a person actually says, and a long
		# body must not push them off the end.
		my $text = join(' ', grep { defined && length }
			$title, $summary, @aliases,
			$title, $summary, @aliases,
			@parts);
		push @docs, {
			id => $id,
			app => ($entry->{'app'} // $topic->{'app'} // ''),
			title => $title,
			head => \%head,
			body => \%body,
			text => $text,
		};
	}
	# App actions are not help topics: the catalogue alone can rank "Accounting"
	# but can never name "record_spend". One bounded document per declared action
	# gives the semantic layer the exact action, while the app's topic still
	# supplies the words and the briefing.
	my %seen_action;
	foreach my $act (@gb::app_actions) {
		next unless ref $act eq 'HASH';
		my $app = $act->{'app'} // '';
		my $do = $act->{'do'} // '';
		next unless length $app && length $do;
		next if $seen_action{ $app . '/' . $do }++;
		my $desc = $act->{'desc'} // '';
		my $action_kind = (($act->{'kind'} // '') eq 'write') ? 'write' : 'read';
		my $head_text = join(' ', $app, split(/_/, $do), $desc);
		my %head;
		$head{$_} += 1 for keys %{ &semantic_tokens($head_text) };
		my @body_parts = ($desc);
		my $params = ref $act->{'params'} eq 'HASH' ? $act->{'params'} : {};
		foreach my $name (sort keys %{$params}) {
			my $info = $params->{$name};
			push @body_parts, join(' ', $name, (defined $info && !ref $info ? "$info" : ''));
		}
		my %body;
		$body{$_} += 1 for keys %{ &semantic_tokens(join(' ', grep { defined && length } @body_parts)) };
		next unless %head || %body;
		my $text = join(' ', grep { defined && length } $head_text, $head_text, @body_parts);
		$text = substr($text, 0, 4000) if length($text) > 4000;
		push @docs, {
			id => 'action:' . $app . '/' . $do,
			kind => 'action',
			action_kind => $action_kind,
			app => $app,
			action => $do,
			title => join(' ', map { ucfirst } split(/_/, $do)),
			head => \%head,
			body => \%body,
			text => $text,
		};
	}
	# The health vocabulary: every emotion, body part and ailment the Guide can
	# hear, so a paraphrase reaches the feel action and carries the canonical
	# reading. It is data, rebuilt with the rest of the index.
	push @docs, @{ &semantic_health_vocabulary_documents() };
	%SEMANTIC_DOCS_MEMO = ( sig => $sig, docs => \@docs );
	return \@docs;
}

# One document per health term. The aliases are head words, so the word the
# person actually used ranks the term; the vocabulary payload rides to the
# scope so the prompt can name the canonical feeling, kind and zone without a
# second lookup.
sub semantic_health_vocabulary_documents {
	return [] unless defined &subs::health_vocabulary_terms;
	my $terms = eval { &subs::health_vocabulary_terms() } || [];
	my @docs;
	foreach my $term ( @{$terms} ) {
		next unless ref $term eq 'HASH';
		my $id = $term->{'id'} // '';
		my $kind_of = $term->{'kind_of'} // '';
		next unless length $id && length $kind_of;
		my @aliases = grep { defined && !ref && length } @{ $term->{'aliases'} || [] };
		my $title = $term->{'label'} // $id;
		my $head_text = join(' ', $title, @aliases);
		my %head;
		$head{$_} += 1 for keys %{ &semantic_tokens($head_text) };
		my $body_text = join(' ', grep { defined && !ref && length }
			$title, @aliases, $term->{'kind'} // '', $term->{'zone'} // '',
			$term->{'weather'} // '', $term->{'subtype'} // '',
			'health feel feeling body');
		my %body;
		$body{$_} += 1 for keys %{ &semantic_tokens($body_text) };
		next unless %head || %body;
		push @docs, {
			id => 'health-vocab:' . $kind_of . ':' . $id,
			kind => 'vocabulary',
			app => 'health',
			action => 'feel',
			vocabulary => {
				term => $id,
				kind_of => $kind_of,
				emotion => $term->{'emotion'} // '',
				kind => $term->{'kind'} // '',
				zone => $term->{'zone'} // '',
				weather => $term->{'weather'} // '',
				polarity => $term->{'polarity'} // 50,
			},
			title => $title,
			head => \%head,
			body => \%body,
			text => join(' ', $head_text, $head_text, $body_text),
		};
	}
	return \@docs;
}

# The documents an index build actually reads: the help catalogue, plus the
# learned turns when a caller asks for them. A test or a bare build keeps the
# catalogue alone, so the vectors never depend on this machine's conversation
# history by accident; the scheduled rebuild and the CLI ask for the learned
# layer explicitly.
sub semantic_index_documents {
	my ($opts) = @_;
	$opts = {} unless ref $opts eq 'HASH';
	my $docs = ref $opts->{'documents'} eq 'ARRAY' ? $opts->{'documents'} : &semantic_documents();
	my @all = @{$docs};
	push @all, @{ &semantic_learned_documents($opts) || [] } if $opts->{'learned'};
	return \@all;
}

# The exact app action a successful turn ran, taken from action_args alone. A
# missing or malformed `do` is no action; no other key is ever read.
sub _semantic_learned_do {
	my ($args) = @_;
	my $decoded = $args;
	if (defined $args && !ref $args && length $args) {
		$decoded = eval { decode_json $args };
	}
	return '' unless ref $decoded eq 'HASH';
	my $do = $decoded->{'do'};
	return '' if !defined $do || ref $do;
	$do =~ s/^\s+|\s+$//g;
	return $do;
}

# Successful acting turns from the Guide's own ledger, one document per distinct
# question shape and action. Only a turn that worked is a label: a bad verdict,
# a failed or undone outcome, or a turn with no action teaches nothing. The
# question is the text (so the person's own words become a vector), the action
# and app are the head, and nothing from action_args, an error or an answer is
# ever read except the one `do` that names the exact action.
sub semantic_learned_documents {
	my ($opts) = @_;
	$opts = {} unless ref $opts eq 'HASH';
	my $days = int($opts->{'days'} // $SEMANTIC_LEARNED_DAYS);
	$days = 1 if $days < 1;
	my $limit = int($opts->{'limit'} // $SEMANTIC_LEARNED_LIMIT);
	$limit = 1 if $limit < 1;
	$limit = 2000 if $limit > 2000;
	my $since = int(time() * 1000) - $days * 86400 * 1000;
	my $rs = eval {
		&subs::db_query(
			'select uuid, question, action, action_args, action_app, window_app from guide_turn'
			. " where action is not null and action <> '' and timestamp >= ?"
			. " and coalesce(path, '') <> 'semantic_shadow'"
			. ' and (verdict = ? or outcome in (?, ?))'
			. ' and (verdict is null or verdict <> ?)'
			. ' and (outcome is null or outcome not in (?, ?))'
			. ' order by cast(timestamp as integer) desc limit ' . $limit,
			"$since", '1', 'confirmed', 'verified', '0', 'failed', 'undone');
	};
	return [] unless $rs;
	# Mojo::SQLite::Results->hashes is a blessed arrayref, not a plain one.
	my $rows = eval { $rs->hashes } || [];
	return [] unless ref $rows;
	my @docs;
	my %seen;
	foreach my $row (@{$rows}) {
		next unless ref $row eq 'HASH';
		my $question = $row->{'question'} // '';
		next unless length $question;
		my $action = $row->{'action'} // '';
		next unless length $action;
		my $app = $row->{'action_app'} // '';
		$app = $row->{'window_app'} // '' unless length $app;
		next unless length $app;
		# The action column names the verb ("app" for an app action); the exact
		# action is the `do` inside action_args. Read only that key: a param, a
		# note, an amount, an answer or an error never becomes index text.
		my $do = &_semantic_learned_do($row->{'action_args'});
		my @qtok = sort keys %{ &semantic_tokens($question) };
		next unless @qtok;
		my $label = length($do) ? $do : $action;
		my $key = $label . "\x1f" . $app . "\x1f" . join(' ', @qtok);
		next if $seen{$key}++;
		my %head;
		$head{$_} += 2 for keys %{ &semantic_tokens(
			join(' ', split(/_/, $label), $app)) };
		my %body;
		$body{$_} += 1 for keys %{ &semantic_tokens($question) };
		my $title = join(' ', map { ucfirst } split(/_/, $label));
		push @docs, {
			id => 'learned:' . ($row->{'uuid'} // $key),
			app => $app,
			title => $title,
			kind => length($do) ? 'learned-action' : 'learned',
			action => $label,
			action_kind => length($do) ? &_semantic_action_kind($app, $do) : '',
			head => \%head,
			body => \%body,
			text => join(' ', $title, $app, $question),
			weight => $SEMANTIC_LEARNED_WEIGHT,
		};
	}
	return \@docs;
}

# The help topic that owns an app, for a learned hit that names an action rather
# than a page. The app's own topic wins over a second page that mentions it.
sub semantic_topic_for_app {
	my ($app) = @_;
	return '' unless defined $app && length $app;
	my $docs = &semantic_documents();
	my $pick = '';
	foreach my $doc (@{$docs}) {
		next unless ref $doc eq 'HASH';
		next unless ($doc->{'app'} // '') eq $app;
		my $id = $doc->{'id'} // '';
		$pick = $id if !length $pick || $id eq $app;
	}
	return $pick;
}

# A hash of the documents' own words. The index carries it, so --if-stale can
# tell whether the catalogue changed since the vectors were built.
sub semantic_source_hash {
	my ($documents) = @_;
	$documents = &semantic_documents() unless ref $documents eq 'ARRAY';
	my @parts;
	foreach my $doc (@{$documents}) {
		next unless ref $doc eq 'HASH';
		my ($head, $body) = &_semantic_doc_fields($doc);
		push @parts, join("\x1e",
			$doc->{'id'} // '', $doc->{'app'} // '', $doc->{'title'} // '',
			$doc->{'kind'} // '', $doc->{'action_kind'} // '',
			join(',', sort keys %{$head}), join(',', sort keys %{$body}),
			($doc->{'text'} // ''),
		);
	}
	return sha256_hex(join("\x1f", @parts));
}

# The exact text a model backend embeds for a document. The build truncates at
# 4000 characters; every path that hashes or embeds a document goes through this
# one sub, so the stored hash and the embedded text cannot drift apart.
sub _semantic_embed_text {
	my ($doc) = @_;
	$doc = {} unless ref $doc eq 'HASH';
	return substr($doc->{'text'} // ($doc->{'title'} // ''), 0, 4000);
}

# A stable hash of a document's embedded text. The index stores it beside the
# vector, so a rebuild can tell which documents actually changed and reuse the
# rest without another model call.
sub _semantic_doc_text_hash {
	my ($doc) = @_;
	return sha256_hex(&_semantic_embed_text($doc));
}

# Token strings for a model row: the model ranks by meaning; storing the
# expanded head/body words lets a query fuse IDF lexical evidence with cosine.
sub _semantic_row_words {
	my ($doc) = @_;
	my ($head, $body) = &_semantic_doc_fields($doc);
	return (join(' ', sort keys %{$head}), join(' ', sort keys %{$body}));
}

# A model row built from a fresh embedding: normalize, then apply the document's
# weight (a learned turn is deliberately lighter than a help page).
sub _semantic_model_row {
	my ($doc, $vector) = @_;
	$doc = {} unless ref $doc eq 'HASH';
	my ($head_words, $body_words) = &_semantic_row_words($doc);
	my @vector = map { 0 + $_ } @{ ref $vector eq 'ARRAY' ? $vector : [] };
	&_semantic_normalize(\@vector);
	my $weight = $doc->{'weight'} // 1;
	if ($weight != 1) {
		$_ *= $weight for @vector;
	}
	return {
		id => ($doc->{'id'} // ''),
		app => ($doc->{'app'} // ''),
		title => ($doc->{'title'} // ''),
		kind => ($doc->{'kind'} // ''),
		action => ($doc->{'action'} // ''),
		action_kind => ($doc->{'action_kind'} // ''),
		head_words => $head_words,
		body_words => $body_words,
		text_hash => &_semantic_doc_text_hash($doc),
		vector => \@vector,
	};
}

# A model row whose vector is reused from the previous index. It is already
# normalized and weighted, so it is copied verbatim (never scaled twice).
sub _semantic_model_row_cached {
	my ($doc, $vector) = @_;
	$doc = {} unless ref $doc eq 'HASH';
	my ($head_words, $body_words) = &_semantic_row_words($doc);
	return {
		id => ($doc->{'id'} // ''),
		app => ($doc->{'app'} // ''),
		title => ($doc->{'title'} // ''),
		kind => ($doc->{'kind'} // ''),
		action => ($doc->{'action'} // ''),
		action_kind => ($doc->{'action_kind'} // ''),
		head_words => $head_words,
		body_words => $body_words,
		text_hash => &_semantic_doc_text_hash($doc),
		vector => [ map { 0 + $_ } @{ ref $vector eq 'ARRAY' ? $vector : [] } ],
	};
}

# Vectors are stored as packed base64 float32 (four bytes a value) instead of
# JSON number arrays: the file is several times smaller and loads without
# parsing thousands of decimal numbers. semantic_load accepts both shapes, so an
# index written by an older build still loads.
sub _semantic_pack_vector {
	my ($array) = @_;
	return undef unless ref $array eq 'ARRAY';
	require MIME::Base64;
	return MIME::Base64::encode_base64(pack('f*', map { 0 + $_ } @{$array}), '');
}

sub _semantic_unpack_vector {
	my ($b64) = @_;
	return undef unless defined $b64 && !ref $b64 && length $b64;
	require MIME::Base64;
	my $bytes = eval { MIME::Base64::decode_base64($b64) };
	return undef unless defined $bytes && length $bytes;
	my @v = unpack('f*', $bytes);
	return \@v;
}

# A model build persists each completed embedding batch in a sidecar beside
# the index, so a killed build resumes instead of re-embedding the corpus. The
# live index keeps its previous rows until the whole build succeeds.
sub _semantic_partial_path {
	my ($path) = @_;
	return $path . '.partial.json';
}

sub _semantic_partial_read {
	my ($path, $backend, $model, $use_prefix) = @_;
	my $file = &_semantic_partial_path($path);
	return {} unless -f $file;
	my $raw = eval { read_file($file) };
	my $data = defined $raw && length $raw ? eval { decode_json($raw) } : undef;
	return {} unless ref $data eq 'HASH';
	return {} unless ($data->{'version'} // 0) == $SEMANTIC_VERSION
		&& ($data->{'backend'} // '') eq $backend
		&& ($data->{'model'} // '') eq $model
		&& int($data->{'prefix'} // 0) == ($use_prefix ? 1 : 0);
	return ref $data->{'docs'} eq 'HASH' ? $data->{'docs'} : {};
}

sub _semantic_partial_write {
	my ($path, $backend, $model, $use_prefix, $docs) = @_;
	my $file = &_semantic_partial_path($path);
	my $json = encode_json({
		version => $SEMANTIC_VERSION, backend => $backend, model => $model,
		prefix => ($use_prefix ? 1 : 0), updated => int(time()), docs => $docs,
	});
	my $tmp = $file . '.tmp.' . $$;
	open(my $fh, '>:raw', $tmp) or return 0;
	print {$fh} $json or do { close $fh; unlink $tmp; return 0 };
	close($fh) or do { unlink $tmp; return 0 };
	unless (rename($tmp, $file)) { unlink $tmp; return 0; }
	return 1;
}

# Write one built index atomically and describe it. The result carries the
# backend and model so the CLI and the report can say what produced the file.
sub _semantic_write_index {
	my ($index, $path) = @_;
	my %stored = %{$index};
	my @stored_docs;
	foreach my $row (@{ $index->{'docs'} || [] }) {
		next unless ref $row eq 'HASH';
		my %r = %{$row};
		foreach my $field (qw(vector head body)) {
			next unless ref $r{$field} eq 'ARRAY';
			my $packed = &_semantic_pack_vector($r{$field});
			next unless defined $packed;
			$r{$field . '_f32'} = $packed;
			delete $r{$field};
		}
		push @stored_docs, \%r;
	}
	$stored{'docs'} = \@stored_docs if @stored_docs;
	my $json = encode_json(\%stored);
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
	&_semantic_query_cache_clear();
	&_semantic_embed_cache_clear();
	return {
		ok => 1,
		path => $path,
		dim => $index->{'dim'},
		count => scalar @{ $index->{'docs'} || [] },
		backend => $index->{'backend'},
		model => $index->{'model'},
		pdl => (&semantic_pdl_available() ? 1 : 0),
		source_hash => $index->{'source_hash'},
		embedded => ($index->{'embedded'} // 0),
		bytes => length($json),
	};
}

# One embedding call, with a short failure cooldown. A model-backed index on a
# machine whose provider is down must not add an HTTP timeout to every lexical
# miss: after one failure, the next minute answers immediately with the error
# and the lexical Guide/voice turn carries on without a semantic scope.
sub _semantic_embed {
	my ($texts, $model, $opts) = @_;
	my $now = time;
	return { ok => 0, error => 'the embedding service is cooling down after a failure' }
		if $SEMANTIC_EMBED_FAIL_UNTIL > $now;
	my $r = eval { &ai_embedding_texts($texts, $model, $opts) };
	$r = { ok => 0, error => ($@ || 'the embedding service is unavailable') }
		unless ref $r eq 'HASH';
	if (!$r->{'ok'}) {
		$SEMANTIC_EMBED_FAIL_UNTIL = $now + $SEMANTIC_EMBED_FAIL_TTL;
		return $r;
	}
	$SEMANTIC_EMBED_FAIL_UNTIL = 0;
	return $r;
}

# nomic-embed-text is trained with task prefixes; a query and a document are
# embedded with their own prefix so a short question matches a longer page.
# Other embedders take the plain text.
sub _semantic_is_nomic {
	my ($model) = @_;
	return (defined $model && $model =~ /nomic/i) ? 1 : 0;
}

sub _semantic_prefix_document {
	my ($model, $text) = @_;
	return &_semantic_is_nomic($model) ? ('search_document: ' . $text) : $text;
}

sub _semantic_prefix_query {
	my ($model, $text) = @_;
	return &_semantic_is_nomic($model) ? ('search_query: ' . $text) : $text;
}

# The per-text vector cache: the scope, the rerank and a learned hint in one
# turn all ask for the same question, and a rerank re-asks the same candidates.
# An injected embedder (tests, a caller with its own transport) is never cached.
sub _semantic_embed_cached {
	my ($texts, $model, $opts) = @_;
	$texts = [] unless ref $texts eq 'ARRAY';
	return &_semantic_embed($texts, $model, $opts) unless @{$texts};
	my $m = (defined $model && length $model) ? $model : 'nomic-embed-text';
	my ($now, $ttl) = (time(), $SEMANTIC_EMBED_CACHE_TTL);
	my (@out, @miss_idx, @miss_texts, @miss_key);
	for my $i (0 .. $#{$texts}) {
		my $raw = defined $texts->[$i] ? "$texts->[$i]" : '';
		my $key = $m . "\x1f" . sha256_hex($raw);
		my $hit = $SEMANTIC_EMBED_CACHE{$key};
		if (ref $hit eq 'HASH' && $hit->{'at'} > $now - $ttl
			&& ref $hit->{'vector'} eq 'ARRAY') {
			$out[$i] = [ @{ $hit->{'vector'} } ];
		}
		else {
			push @miss_idx, $i;
			push @miss_texts, $texts->[$i];
			push @miss_key, $key;
		}
	}
	my (%result, $dim);
	if (@miss_idx) {
		my $r = &_semantic_embed(\@miss_texts, $m, $opts);
		return $r unless ref $r eq 'HASH' && $r->{'ok'};
		%result = %{$r};
		$dim = $r->{'dim'};
		my $embs = ref $r->{'embeddings'} eq 'ARRAY' ? $r->{'embeddings'} : [];
		return { ok => 0, error => 'the embedding service returned no vectors' }
			unless @{$embs} == @miss_idx;
		for my $j (0 .. $#miss_idx) {
			my $i = $miss_idx[$j];
			my $vec = $embs->[$j];
			$out[$i] = $vec;
			next unless ref $vec eq 'ARRAY' && @{$vec};
			my $copy = [ map { 0 + $_ } @{$vec} ];
			$SEMANTIC_EMBED_CACHE{ $miss_key[$j] } = { at => $now, vector => $copy };
			push @SEMANTIC_EMBED_CACHE_ORDER, $miss_key[$j];
			while (@SEMANTIC_EMBED_CACHE_ORDER > $SEMANTIC_EMBED_CACHE_MAX) {
				my $old = shift @SEMANTIC_EMBED_CACHE_ORDER;
				delete $SEMANTIC_EMBED_CACHE{$old} if defined $old;
			}
		}
	}
	unless (defined $dim) {
		my $first = $out[0];
		$dim = ref $first eq 'ARRAY' ? scalar @{$first} : 0;
	}
	$result{'embeddings'} = \@out;
	$result{'dim'} = $dim if defined $dim;
	$result{'ok'} = 1;
	$result{'model'} = $m unless defined $result{'model'};
	return \%result;
}

# Build the index from the catalogue (or an explicit document list for a test).
# The hashed backend reads the document frequency once and writes two fields;
# the model backend asks the embedding service for one vector per topic. A
# failed model build returns its error and leaves the previous index in place.
# A model rebuild is incremental: a document whose text hash is unchanged and
# whose backend/model still match keeps its stored vector, so only the new or
# changed documents reach the model. A changed backend or model, a width
# mismatch, or a legacy index with no per-document hashes embeds them all.
sub semantic_build {
	my ($opts) = @_;
	$opts = {} unless ref $opts eq 'HASH';
	my $docs = &semantic_index_documents($opts);
	return { ok => 0, error => 'no documents to index' } unless @{$docs};
	my $path = &semantic_index_path($opts->{'path'});
	my $backend = lc($opts->{'backend'} // 'hashed');
	$backend = 'hashed' unless length $backend;

	if ($backend ne 'hashed') {
		my $model = $opts->{'model'} // 'nomic-embed-text';
		# nomic-embed-text is trained with task prefixes; an index records whether
		# its stored vectors used them, so an older prefixless index still ranks
		# with its own query format until it is rebuilt.
		my $use_prefix = &_semantic_is_nomic($model) ? 1 : 0;
		# A slow machine can cold-load the model for longer than a query may wait:
		# a build takes its own batch size and timeout, set by the caller or the
		# settings the scheduled rebuild uses.
		my $batch = int($opts->{'batch'} // 32);
		$batch = 1 if $batch < 1;
		$batch = 256 if $batch > 256;
		my $connect_timeout = int($opts->{'connect_timeout'} // 8);
		$connect_timeout = 1 if $connect_timeout < 1;
		my $request_timeout = int($opts->{'request_timeout'} // 300);
		$request_timeout = 5 if $request_timeout < 5;
		my $embed_opts = {
			connect_timeout => $connect_timeout,
			request_timeout => $request_timeout,
			batch => $batch,
		};
		$embed_opts->{'concurrency'} = int($opts->{'concurrency'})
			if defined $opts->{'concurrency'};

		# The previous index is the cache. The scheduled rebuild hands it in;
		# the CLI and a bare build read the file beside the path they write.
		# Reuse needs the same version, backend and model, plus a stored hash
		# and vector on the old row. A legacy index (no hashes) matches nothing
		# and so rebuilds once, gaining the hashes.
		my $prev = ref $opts->{'index'} eq 'HASH' ? $opts->{'index'} : eval { &semantic_load($path) };
		my %prev_by_id;
		my $compatible = 0;
		if (ref $prev eq 'HASH'
			&& ($prev->{'version'} // 0) == $SEMANTIC_VERSION
			&& ($prev->{'backend'} // '') eq $backend
			&& ($prev->{'model'} // '') eq $model
			&& int($prev->{'prefix'} // 0) == $use_prefix
			&& ref $prev->{'docs'} eq 'ARRAY') {
			foreach my $row (@{ $prev->{'docs'} }) {
				next unless ref $row eq 'HASH';
				my $id = $row->{'id'} // '';
				next unless length $id;
				next unless defined $row->{'text_hash'} && length $row->{'text_hash'};
				next unless ref $row->{'vector'} eq 'ARRAY' && @{ $row->{'vector'} };
				$prev_by_id{$id} = $row;
			}
			$compatible = 1;
		}

		my %reuse;
		my (@texts, @embed_idx);
		my $partial = &_semantic_partial_read($path, $backend, $model, $use_prefix);
		for my $i (0 .. $#{$docs}) {
			my $doc = $docs->[$i];
			my $hash = &_semantic_doc_text_hash($doc);
			my $id = $doc->{'id'} // '';
			my $row = $compatible ? $prev_by_id{$id} : undef;
			if ($row && ($row->{'text_hash'} // '') eq $hash) {
				$reuse{$i} = $row->{'vector'};
			}
			elsif (ref $partial->{$id} eq 'HASH'
				&& ($partial->{$id}{'text_hash'} // '') eq $hash) {
				my $vec = &_semantic_unpack_vector($partial->{$id}{'vector_f32'});
				if (ref $vec eq 'ARRAY' && @{$vec}) {
					$reuse{$i} = $vec;
				}
				else {
					push @embed_idx, $i;
					my $text = &_semantic_embed_text($doc);
					push @texts, ($use_prefix ? &_semantic_prefix_document($model, $text) : $text);
				}
			}
			else {
				push @embed_idx, $i;
				my $text = &_semantic_embed_text($doc);
				push @texts, ($use_prefix ? &_semantic_prefix_document($model, $text) : $text);
			}
		}

		# Persist completed batches to the sidecar through the embed callback; a
		# failed or killed build keeps them for the next run.
		my %partial_docs = %{$partial};
		my $embed_batches = sub {
			my ($list_texts, $list_idx) = @_;
			my $on_batch = sub {
				my ($bi, $vectors) = @_;
				my $start = $bi * $batch;
				for my $j (0 .. $#$vectors) {
					my $pos = $start + $j;
					last if $pos > $#$list_idx;
					my $i = $list_idx->[$pos];
					my $vec = $vectors->[$j];
					next unless ref $vec eq 'ARRAY' && @{$vec};
					my $doc = $docs->[$i];
					my $id = $doc->{'id'} // '';
					next unless length $id;
					$partial_docs{$id} = {
						text_hash => &_semantic_doc_text_hash($doc),
						dim => scalar(@{$vec}),
						vector_f32 => &_semantic_pack_vector($vec),
					};
				}
				&_semantic_partial_write($path, $backend, $model, $use_prefix, \%partial_docs);
			};
			my %o = (%{$embed_opts}, on_batch => $on_batch);
			return &_semantic_embed($list_texts, $model, \%o);
		};

		my $embedded = scalar @embed_idx;
		my $dim;
		my @rows;
		if (@embed_idx) {
			&subs::subprocessor_keepalive();
			my $emb = $embed_batches->(\@texts, \@embed_idx);
			&subs::subprocessor_keepalive();
			return $emb unless $emb->{'ok'};
			$dim = $emb->{'dim'};
			# The same backend/model name must not silently mix widths. If a
			# cached vector disagrees with the fresh embedding, the cache is
			# untrustworthy: embed the whole catalogue again.
			my $mismatch = 0;
			foreach my $i (keys %reuse) {
				$mismatch = 1 if scalar(@{ $reuse{$i} }) != $dim;
				last if $mismatch;
			}
			if ($mismatch) {
				%reuse = ();
				unlink &_semantic_partial_path($path);
				%partial_docs = ();
				my @all_idx = (0 .. $#{$docs});
				my @all = map {
					my $text = &_semantic_embed_text($_);
					$use_prefix ? &_semantic_prefix_document($model, $text) : $text;
				} @{$docs};
				&subs::subprocessor_keepalive();
				my $full = $embed_batches->(\@all, \@all_idx);
				&subs::subprocessor_keepalive();
				return $full unless $full->{'ok'};
				$dim = $full->{'dim'};
				$embedded = scalar @{$docs};
				for my $i (0 .. $#{$docs}) {
					$rows[$i] = &_semantic_model_row($docs->[$i], $full->{'embeddings'}[$i]);
				}
			}
			else {
				my %fresh;
				$fresh{ $embed_idx[$_] } = $emb->{'embeddings'}[$_] for 0 .. $#embed_idx;
				for my $i (0 .. $#{$docs}) {
					$rows[$i] = exists $reuse{$i}
						? &_semantic_model_row_cached($docs->[$i], $reuse{$i})
						: &_semantic_model_row($docs->[$i], $fresh{$i});
				}
			}
		}
		else {
			# Every document is cached: no model call at all.
			$dim = int($prev->{'dim'} // 0);
			$dim = scalar(@{ $reuse{ (keys %reuse)[0] } }) unless $dim > 0;
			for my $i (0 .. $#{$docs}) {
				$rows[$i] = &_semantic_model_row_cached($docs->[$i], $reuse{$i});
			}
		}
		my $written = &_semantic_write_index({
			version => $SEMANTIC_VERSION,
			dim => $dim,
			backend => $backend,
			model => $model,
			prefix => $use_prefix,
			pdl => (&semantic_pdl_available() ? 1 : 0),
			source_hash => &semantic_source_hash($docs),
			built_at => int(time() * 1000),
			embedded => $embedded,
			docs => \@rows,
		}, $path);
		unlink &_semantic_partial_path($path) if ref $written eq 'HASH' && $written->{'ok'};
		return $written;
	}

	my $dim = int($opts->{'dim'} // $SEMANTIC_DIM);
	$dim = 64 if $dim < 64;
	$dim = 4096 if $dim > 4096;
	my @df = (0) x $dim;
	my @fields;
	my %vocab;
	foreach my $doc (@{$docs}) {
		my ($head, $body) = &_semantic_doc_fields($doc);
		my %features;
		$features{ &_semantic_hash($_) % $dim } = 1 for keys %{$head}, keys %{$body};
		$df[$_]++ for keys %features;
		$vocab{$_} = 1 for grep { length($_) >= 3 && length($_) <= 40 } keys %{$head}, keys %{$body};
		push @fields, [ $head, $body ];
	}
	my $n = scalar @{$docs};
	my @idf = map { log(($n + 1) / ($_ + 1)) + 1 } @df;
	my @rows;
	for my $i (0 .. $#{$docs}) {
		my ($head, $body) = @{ $fields[$i] };
		my @head_vec = (0) x $dim;
		my @body_vec = (0) x $dim;
		foreach my $word (keys %{$head}) {
			my $slot = &_semantic_hash($word) % $dim;
			my $sign = &_semantic_hash_sign($word);
			$head_vec[$slot] += $sign * (1 + log($head->{$word})) * $idf[$slot];
		}
		foreach my $word (keys %{$body}) {
			my $slot = &_semantic_hash($word) % $dim;
			my $sign = &_semantic_hash_sign($word);
			$body_vec[$slot] += $sign * (1 + log($body->{$word})) * $idf[$slot];
		}
		&_semantic_normalize(\@head_vec);
		&_semantic_normalize(\@body_vec);
		my $weight = $docs->[$i]{'weight'} // 1;
		if ($weight != 1) {
			$_ *= $weight for @head_vec, @body_vec;
		}
		push @rows, {
			id => ($docs->[$i]{'id'} // ''),
			app => ($docs->[$i]{'app'} // ''),
			title => ($docs->[$i]{'title'} // ''),
			kind => ($docs->[$i]{'kind'} // ''),
			action => ($docs->[$i]{'action'} // ''),
			action_kind => ($docs->[$i]{'action_kind'} // ''),
			text_hash => &_semantic_doc_text_hash($docs->[$i]),
			head => \@head_vec,
			body => \@body_vec,
		};
	}
	return &_semantic_write_index({
		version => $SEMANTIC_VERSION,
		dim => $dim,
		backend => 'hashed',
		hash_version => $SEMANTIC_HASH_VERSION,
		vocab => [ sort keys %vocab ],
		pdl => (&semantic_pdl_available() ? 1 : 0),
		source_hash => &semantic_source_hash($docs),
		built_at => int(time() * 1000),
		embedded => 0,
		idf => \@idf,
		docs => \@rows,
	}, $path);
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
	foreach my $row (@{ $index->{'docs'} }) {
		next unless ref $row eq 'HASH';
		foreach my $field (qw(vector head body)) {
			next if ref $row->{$field} eq 'ARRAY';
			my $packed = $row->{$field . '_f32'};
			next unless defined $packed;
			my $v = &_semantic_unpack_vector($packed);
			next unless ref $v eq 'ARRAY';
			$row->{$field} = $v;
			delete $row->{$field . '_f32'};
		}
	}
	$SEMANTIC_CACHE{$file} = { mtime => $mtime, index => $index };
	return $index;
}

# Rank the documents against a query. PDL does the matrix product when it is
# installed; the pure-Perl loop is the same arithmetic and the same ranking.
sub semantic_query {
	my ($text, $opts) = @_;
	$opts = {} unless ref $opts eq 'HASH';
	$text = defined $text ? "$text" : '';
	my $explicit_index = ref $opts->{'index'} eq 'HASH';
	my $index = $explicit_index ? $opts->{'index'} : &semantic_load($opts->{'path'});
	return { ok => 0, error => 'no semantic index' } unless ref $index eq 'HASH';
	my $dim = int($index->{'dim'} // 0);
	return { ok => 0, error => 'the semantic index has no width' } unless $dim > 0;
	my $want = lc($opts->{'backend'} // '');
	my $cache_key = '';
	if (!$explicit_index) {
		my $file = &semantic_index_path($opts->{'path'});
		my $mtime = (stat($file))[9] // 0;
		my $query_text = defined $text ? "$text" : '';
		$cache_key = join("\x1f", $file, $mtime,
			($index->{'backend'} // 'hashed'), ($index->{'model'} // ''), $want,
			sha256_hex($query_text));
		my $hit = $SEMANTIC_QUERY_CACHE{$cache_key};
		if (ref $hit eq 'HASH' && $hit->{'at'} > time() - $SEMANTIC_QUERY_CACHE_TTL) {
			my $limit = int($opts->{'limit'} // 5);
			$limit = 1 if $limit < 1;
			my $all = $hit->{'rows'} || [];
			my @rows = @$all > $limit ? @$all[0 .. $limit - 1] : @$all;
			@rows = map { { %{$_} } } @rows;
			return { ok => 1, backend => $hit->{'backend'}, dim => $hit->{'dim'}, matches => \@rows };
		}
		delete $SEMANTIC_QUERY_CACHE{$cache_key} if exists $SEMANTIC_QUERY_CACHE{$cache_key};
	}
	my $model_backend = ($index->{'backend'} // 'hashed') ne 'hashed';
	my $backend = 'pure';
	my @query;
	if ($model_backend) {
		my $embed_text = $index->{'prefix'} ? &_semantic_prefix_query($index->{'model'}, $text) : $text;
		my $emb = &_semantic_embed_cached([$embed_text], $index->{'model'});
		return { ok => 0, error => ((ref $emb eq 'HASH' && ($emb->{'error'} // '')) || 'the embedding service is unavailable') }
			unless ref $emb eq 'HASH' && $emb->{'ok'};
		@query = map { 0 + $_ } @{ $emb->{'embeddings'}[0] || [] };
		return { ok => 0, error => 'the query embedding width does not match the index' }
			unless @query == $dim;
		&_semantic_normalize(\@query);
		$backend = 'ollama';
	}
	else {
		my $tokens = &semantic_tokens($text);
		my $idf = ref $index->{'idf'} eq 'ARRAY' ? $index->{'idf'} : [];
		my $hash_version = int($index->{'hash_version'} // 1);
		my %qweight = map { $_ => 1 } keys %{$tokens};
		# A typo against the indexed vocabulary gets a lighter fuzzy expansion
		# (an edit or two, at most two candidates); an exact word is untouched.
		if (ref $index->{'vocab'} eq 'ARRAY' && @{ $index->{'vocab'} }) {
			my $vocab_h = $index->{'__vocab_hash'};
			unless (ref $vocab_h eq 'HASH') {
				$vocab_h = $index->{'__vocab_hash'} = { map { $_ => 1 } @{ $index->{'vocab'} } };
			}
			my $by_len = $index->{'__vocab_len'};
			unless (ref $by_len eq 'HASH') {
				my %b;
				push @{ $b{ length($_) } }, $_ for @{ $index->{'vocab'} };
				$by_len = $index->{'__vocab_len'} = \%b;
			}
			foreach my $w (sort keys %qweight) {
				next if $vocab_h->{$w};
				next if length($w) < 4 || $w =~ /^\d+$/;
				my $max = length($w) <= 5 ? 1 : 2;
				my @best;
				for my $len (length($w) - $max .. length($w) + $max) {
					foreach my $v ( @{ $by_len->{$len} || [] } ) {
						if (&_semantic_edit_within($w, $v, $max)) {
							push @best, $v;
							last if @best >= 2;
						}
					}
					last if @best >= 2;
				}
				foreach my $v ( @best ) {
					$qweight{$v} = (($qweight{$v} // 0) >= 1) ? $qweight{$v} : 0.6;
				}
			}
		}
		@query = (0) x $dim;
		foreach my $word (sort keys %qweight) {
			my $slot = &_semantic_hash($word) % $dim;
			my $sign = $hash_version >= 2 ? &_semantic_hash_sign($word) : 1;
			$query[$slot] += $sign * $qweight{$word} * (defined $idf->[$slot] ? $idf->[$slot] : 1);
		}
		&_semantic_normalize(\@query);
	}
	my @scores;
	if ($model_backend) {
		if (($want eq '' || $want eq 'pdl') && &semantic_pdl_available()) {
			$backend = eval {
				my $matrix = $index->{'__pdl'}{'model'};
				$matrix = $index->{'__pdl'}{'model'} = pdl([ map { $_->{'vector'} } @{ $index->{'docs'} } ]) unless defined $matrix;
				my $vector = pdl([ map { [$_] } @query ]);
				@scores = ($matrix x $vector)->list;
				'ollama';
			} || 'ollama';
		}
		unless (@scores == @{ $index->{'docs'} }) {
			@scores = map { &_semantic_dot((ref $_->{'vector'} eq 'ARRAY' ? $_->{'vector'} : []), \@query) }
				@{ $index->{'docs'} };
			$backend = 'ollama';
		}
		# Fuse cosine with IDF-weighted lexical evidence (head words first) by
		# reciprocal rank fusion; without any lexical overlap cosine stands alone.
		my @mdocs = @{ $index->{'docs'} };
		if (@scores == @mdocs && @mdocs) {
			my $q_tokens = &semantic_tokens($text);
			my @qterms = sort grep { length } keys %{$q_tokens};
			if (@qterms) {
				my $n = scalar @mdocs;
				my @df = (0) x scalar @qterms;
				my (@doc_hits, @doc_head_hits);
				for my $di (0 .. $n - 1) {
					my $d = $mdocs[$di];
					my $hw = defined $d->{'head_words'} ? "$d->{'head_words'}" : '';
					my $bw = defined $d->{'body_words'} ? "$d->{'body_words'}" : '';
					my $hay = ' ' . $hw . ' ' . $bw . ' ';
					my $h_end = length($hw) + 2;
					my (@hits, $hh);
					$hh = 0;
					for my $ti (0 .. $#qterms) {
						my $pos = index($hay, " $qterms[$ti] ");
						next if $pos < 0;
						push @hits, $ti;
						$df[$ti]++;
						$hh++ if $pos < $h_end;
					}
					$doc_hits[$di] = \@hits;
					$doc_head_hits[$di] = $hh;
				}
				my @idf = map {
					$df[$_] > 0 ? log(1 + ($n - $df[$_] + 0.5) / ($df[$_] + 0.5)) : 0
				} 0 .. $#qterms;
				my $idf_total = 0;
				$idf_total += $_ for @idf;
				if ($idf_total > 0) {
					my @lex = (0) x $n;
					for my $di (0 .. $n - 1) {
						my $sum = 0;
						$sum += $idf[$_] for @{ $doc_hits[$di] || [] };
						my $base = $sum / $idf_total;
						my $hs = ($doc_head_hits[$di] // 0) / scalar @qterms;
						$lex[$di] = $base > 0 ? $base + (1 - $base) * 0.15 * $hs : 0;
					}
					my @lex_order = sort {
						$lex[$b] <=> $lex[$a]
							|| ($mdocs[$a]{'id'} // '') cmp ($mdocs[$b]{'id'} // '')
					} grep { $lex[$_] > 0 } 0 .. $n - 1;
					my %lex_rank;
					{
						my ($last, $last_rank);
						for my $i (0 .. $#lex_order) {
							my $di = $lex_order[$i];
							my $v = $lex[$di];
							if (defined $last && abs($v - $last) <= 1e-9) {
								$lex_rank{$di} = $last_rank;
							}
							else {
								$lex_rank{$di} = $i;
								$last_rank = $i;
								$last = $v;
							}
						}
					}
					my @vec_order = sort {
						$scores[$b] <=> $scores[$a]
							|| ($mdocs[$a]{'id'} // '') cmp ($mdocs[$b]{'id'} // '')
					} 0 .. $n - 1;
					my %vec_rank;
					{
						my ($last, $last_rank);
						for my $i (0 .. $#vec_order) {
							my $di = $vec_order[$i];
							my $v = $scores[$di] // 0;
							if (defined $last && abs($v - $last) <= 0.01) {
								$vec_rank{$di} = $last_rank;
							}
							else {
								$vec_rank{$di} = $i;
								$last_rank = $i;
								$last = $v;
							}
						}
					}
					my $K = 60;
					my $max_rrf = (0.5 + 0.5) / ($K + 1);
					my @fused = (0) x $n;
					for my $di (0 .. $n - 1) {
						my $rrf = 0.5 / ($K + 1 + $vec_rank{$di});
						$rrf += 0.5 / ($K + 1 + $lex_rank{$di}) if defined $lex_rank{$di};
						$fused[$di] = $rrf / $max_rrf;
					}
					@scores = @fused;
				}
			}
		}
	}
	else {
		my @combined = map { &_semantic_combined_vector($_, $dim) } @{ $index->{'docs'} };
		if (($want eq '' || $want eq 'pdl') && &semantic_pdl_available()) {
			$backend = eval {
				my $matrix = $index->{'__pdl'}{'combined'};
				$matrix = $index->{'__pdl'}{'combined'} = pdl([ @combined ]) unless defined $matrix;
				my $vector = pdl([ map { [$_] } @query ]);
				@scores = ($matrix x $vector)->list;
				'pdl';
			} || 'pure';
		}
		unless (@scores == @{ $index->{'docs'} }) {
			@scores = map { &_semantic_dot($_, \@query) } @combined;
			$backend = 'pure';
		}
	}
	my @rows;
	for my $i (0 .. $#scores) {
		my $doc = $index->{'docs'}[$i] || {};
		push @rows, {
			id => ($doc->{'id'} // ''),
			app => ($doc->{'app'} // ''),
			title => ($doc->{'title'} // ''),
			kind => ($doc->{'kind'} // ''),
			action => ($doc->{'action'} // ''),
			action_kind => ($doc->{'action_kind'} // ''),
			score => $scores[$i] + 0,
		};
	}
	@rows = sort { $b->{'score'} <=> $a->{'score'} || $a->{'id'} cmp $b->{'id'} } @rows;
	if (length $cache_key) {
		$SEMANTIC_QUERY_CACHE{$cache_key} = {
			at => time(),
			backend => $backend,
			dim => $dim,
			rows => [ map { { %{$_} } } @rows ],
		};
		push @SEMANTIC_QUERY_CACHE_ORDER, $cache_key;
		while (@SEMANTIC_QUERY_CACHE_ORDER > $SEMANTIC_QUERY_CACHE_MAX) {
			my $old = shift @SEMANTIC_QUERY_CACHE_ORDER;
			delete $SEMANTIC_QUERY_CACHE{$old};
		}
	}
	my $limit = int($opts->{'limit'} // 5);
	$limit = 1 if $limit < 1;
	@rows = @rows[0 .. $limit - 1] if @rows > $limit;
	@rows = map { { %{$_} } } @rows;
	return { ok => 1, backend => $backend, dim => $dim, matches => \@rows };
}

# Re-rank a caller's already-bounded candidate list by meaning. The caller hands
# the person's question and the few lexical rows it chose, each as a hash with a
# 'text' string; this embeds the question and those texts and orders them by
# cosine. Only the caller's set is ever embedded - never the ledger - and the
# caller's own hashes come back, so its block shape does not change. Every
# failure (no embedder, a timeout, a missing or wrong-width vector) answers
# ok => 0 and the caller keeps its lexical order; a re-rank is a preference,
# never a dependency.
sub semantic_rerank_rows {
	my ($question, $rows, $opts) = @_;
	$opts = {} unless ref $opts eq 'HASH';
	return { ok => 0, error => 'no candidates to re-rank' }
		unless ref $rows eq 'ARRAY' && @{$rows} > 1;
	$question = defined $question ? "$question" : '';
	return { ok => 0, error => 'no question to re-rank by' } unless length $question;
	my @texts = ($question);
	foreach my $row (@{$rows}) {
		next unless ref $row eq 'HASH';
		push @texts, defined $row->{'text'} ? "$row->{'text'}" : '';
	}
	return { ok => 0, error => 'a candidate has no text' } unless @texts == @{$rows} + 1;
	# A caller (or a test) may inject the embedder; otherwise the same
	# model-backed helper the index uses, with its short failure cooldown. The
	# model defaults to the index's own so a query vector matches a built index.
	# The default path uses the per-text vector cache, so a rerank reuses the
	# question vector the scope already embedded and an unchanged candidate.
	my $embedder = ref $opts->{'embedder'} eq 'CODE' ? $opts->{'embedder'} : undef;
	my $model = (defined $opts->{'model'} && length $opts->{'model'})
		? "$opts->{'model'}" : 'nomic-embed-text';
	my @embed_texts = @texts;
	if (&_semantic_is_nomic($model)) {
		$embed_texts[0] = &_semantic_prefix_query($model, $texts[0]);
		$embed_texts[$_] = &_semantic_prefix_document($model, $texts[$_])
			for 1 .. $#texts;
	}
	my %embed_opts;
	$embed_opts{'connect_timeout'} = int($opts->{'connect_timeout'})
		if defined $opts->{'connect_timeout'};
	$embed_opts{'request_timeout'} = int($opts->{'request_timeout'})
		if defined $opts->{'request_timeout'};
	my $emb = eval {
		$embedder
			? $embedder->(\@embed_texts, $model, \%embed_opts)
			: &_semantic_embed_cached(\@embed_texts, $model, \%embed_opts)
	};
	return { ok => 0, error => ($@ || 'the embedding service is unavailable') }
		unless ref $emb eq 'HASH';
	return { ok => 0, error => (($emb->{'error'} // '') || 'the embedding service is unavailable') }
		unless $emb->{'ok'};
	my $vectors = ref $emb->{'embeddings'} eq 'ARRAY' ? $emb->{'embeddings'} : [];
	return { ok => 0, error => 'the embedding service returned no vectors' }
		unless @{$vectors} == @texts;
	my @query = map { 0 + $_ } @{ ref $vectors->[0] eq 'ARRAY' ? $vectors->[0] : [] };
	my $dim = scalar @query;
	return { ok => 0, error => 'the query embedding is empty' } unless $dim;
	&_semantic_normalize(\@query);
	my @scored;
	for my $i (0 .. $#{$rows}) {
		my $vector = ref $vectors->[$i + 1] eq 'ARRAY' ? $vectors->[$i + 1] : [];
		return { ok => 0, error => 'a candidate embedding width does not match the query' }
			unless scalar(@{$vector}) == $dim;
		my @candidate = map { 0 + $_ } @{$vector};
		&_semantic_normalize(\@candidate);
		push @scored, {
			row => $rows->[$i],
			index => $i,
			score => &_semantic_dot(\@candidate, \@query),
		};
	}
	# A tie keeps the lexical order (the caller's index), so the same fixture
	# ranks the same way twice.
	@scored = sort {
		$b->{'score'} <=> $a->{'score'} || $a->{'index'} <=> $b->{'index'}
	} @scored;
	my $limit = defined $opts->{'limit'} ? int($opts->{'limit'}) : scalar @scored;
	$limit = 1 if $limit < 1;
	$limit = scalar @scored if $limit > @scored;
	@scored = @scored[0 .. $limit - 1];
	return {
		ok => 1,
		dim => $dim,
		rows => [ map { $_->{'row'} } @scored ],
		scores => [ map { $_->{'score'} } @scored ],
	};
}

# An action document names a do; a plain learned document does not.
sub _semantic_is_action {
	my ($row) = @_;
	my $kind = ref $row eq 'HASH' ? ($row->{'kind'} // '') : '';
	return ($kind eq 'action' || $kind eq 'learned-action') ? 1 : 0;
}

# The query's intent, read-only. A ledger write is Accounting's own write; any
# other write verb is a general write; a "how much/what did" question is a read
# even when it carries money nouns. `_guide_write_intent` lives in Guide.pm and
# is reached through the domain loader, so a missing Guide means no general
# write intent rather than a die.
sub _semantic_intent {
	my ($text) = @_;
	$text = defined $text ? "$text" : '';
	return { kind => 'read', app => '' } unless length $text;
	if (eval { &help::ledger_write_intent($text) }) {
		return { kind => 'write', app => 'budget' };
	}
	my $flat = lc $text;
	return { kind => 'read', app => '' }
		if $flat =~ /\b(?:how\s+much|how\s+many|what\s+did|what\s+was|what(?:'s|s)|show|list|read|tell\s+me|balance|total\s+spent|spent\s+(?:this|today|yesterday))\b/;
	return { kind => 'write', app => '' } if eval { &subs::_guide_write_intent($text) };
	return { kind => 'read', app => '' };
}

# Whether an action row fits the intent: same read/write kind, and the intent's
# app when it names one. A learned action whose do is no longer declared ran
# successfully, so it is treated as a write for the filter.
sub _semantic_action_matches_intent {
	my ($row, $intent) = @_;
	return 0 unless &_semantic_is_action($row);
	my $want = ref $intent eq 'HASH' ? ($intent->{'kind'} // '') : '';
	return 0 unless length $want;
	my $have = $row->{'action_kind'} // '';
	$have = 'write' unless length $have;
	return 0 unless $have eq $want;
	my $app = ref $intent eq 'HASH' ? ($intent->{'app'} // '') : '';
	return 0 if length($app) && ($row->{'app'} // '') ne $app;
	return 1;
}

# The scope an action row becomes: the app's help topic when one exists (so the
# briefing and verbs still come from help), with the exact action carried.
sub _semantic_action_scope {
	my ($row, $score) = @_;
	$row = {} unless ref $row eq 'HASH';
	$score = $row->{'score'} unless defined $score;
	my $app = $row->{'app'} // '';
	my $do = $row->{'action'} // '';
	my $topic = &semantic_topic_for_app($app);
	my $scope = $topic ? eval {
		&voice_funnel_scope_for($topic, { score => $score, why => 'semantic-action' })
	} : undef;
	if (!(ref $scope eq 'HASH' && $scope->{'ok'})) {
		$scope = {
			ok => 1,
			id => length($app) ? $app : ($row->{'id'} // ''),
			app => $app,
			title => ($row->{'title'} // $app),
			summary => '',
			briefing => '',
			verbs => {},
			score => $score,
			why => 'semantic-action',
			confidence => '',
		};
	}
	$scope->{'why'} = 'semantic-action';
	$scope->{'app'} = $app if length $app;
	$scope->{'action'} = $do;
	return $scope;
}

# A health vocabulary row as a scope: it names one feeling or body word, so it
# scopes to Health's feel action and carries the canonical reading. Unlike an
# action, it does not wait for a write-intent word: "I have a headache" is a
# read-shaped sentence that still means the feel action.
sub _semantic_vocabulary_scope {
	my ($row) = @_;
	$row = {} unless ref $row eq 'HASH';
	# The index row keeps only the vector fields; the document's own payload is
	# read back from the catalogue, which is the authority for the term.
	my $payload = $row->{'vocabulary'};
	if (ref $payload ne 'HASH') {
		my $docs = &semantic_documents();
		my ($doc) = grep { ($_->{'id'} // '') eq ($row->{'id'} // '') } @{$docs};
		$payload = ref $doc->{'vocabulary'} eq 'HASH' ? $doc->{'vocabulary'} : {};
	}
	my $topic = &semantic_topic_for_app('health');
	my $scope = $topic ? eval {
		&voice_funnel_scope_for($topic, { score => $row->{'score'}, why => 'semantic-vocabulary' })
	} : undef;
	if (!(ref $scope eq 'HASH' && $scope->{'ok'})) {
		$scope = {
			ok => 1, id => 'health', app => 'health', title => 'Health',
			summary => '', briefing => '', verbs => {},
			score => ($row->{'score'} // 0), why => 'semantic-vocabulary', confidence => '',
		};
	}
	$scope->{'why'} = 'semantic-vocabulary';
	$scope->{'app'} = 'health';
	$scope->{'action'} = 'feel';
	$scope->{'vocabulary'} = $payload;
	return $scope;
}

# A help-topic row as a scope. The caller keeps the old threshold/margin rule.
sub _semantic_topic_scope {
	my ($row, $why) = @_;
	return undef unless ref $row eq 'HASH' && length($row->{'id'} // '');
	my $scope = eval {
		&voice_funnel_scope_for($row->{'id'}, { score => $row->{'score'}, why => ($why // 'semantic') })
	};
	return (ref $scope eq 'HASH' && $scope->{'ok'}) ? $scope : undef;
}

# The scope the Guide and the voice should use, when the lexical matcher had
# nothing (or a tie). A weak top, or two scores too close to call, is not a
# scope: the caller keeps its old answer. An action document only wins when its
# read/write kind fits the query's intent and it clears its own app's best help
# page; a mismatched action never overrides a topic.
sub semantic_scope {
	my ($text, $opts) = @_;
	$opts = {} unless ref $opts eq 'HASH';
	# Ask for enough rows to find the app's own topic and the best matching
	# action; the ranking itself is unchanged.
	# Through the retrieval seam (jawnql slice 11): semantic_index_retrieve
	# wraps semantic_query in the pointer/excerpt shape, carrying id, kind,
	# app, action and action_kind, so the ranking below is unchanged while
	# the index sits behind one seam the native jawnql API replaces.
	my $query = eval { &subs::semantic_index_retrieve($text, %{$opts}, limit => 24) };
	return { ok => 0 } unless ref $query eq 'HASH' && $query->{'ok'}
		&& ref $query->{'pointers'} eq 'ARRAY' && @{ $query->{'pointers'} };
	my @matches = @{ $query->{'pointers'} };
	my $threshold = defined $opts->{'threshold'} ? $opts->{'threshold'} : $SEMANTIC_THRESHOLD;
	my $margin = defined $opts->{'margin'} ? $opts->{'margin'} : $SEMANTIC_MARGIN;
	my $intent = &_semantic_intent($text);
	# A write phrase should reach the write action, not only a read action's name.
	# The bonus applies only to a write action on a write-intent query.
	if (($intent->{'kind'} // '') eq 'write') {
		foreach my $row (@matches) {
			next unless (($row->{'action_kind'} // '') eq 'write');
			next unless &_semantic_is_action($row);
			$row->{'score'} = ($row->{'score'} // 0) * $SEMANTIC_ACTION_WRITE_BONUS;
		}
		@matches = sort { $b->{'score'} <=> $a->{'score'} || $a->{'id'} cmp $b->{'id'} } @matches;
	}
	my $top = $matches[0];
	my $second = @matches > 1 ? ($matches[1]{'score'} // 0) : 0;

	# A health vocabulary hit is a reading of the person's words, not a write
	# intent. It scopes to health/feel before the read/write guard, carrying the
	# canonical term so the prompt can state it.
	if (($top->{'kind'} // '') eq 'vocabulary') {
		return { ok => 0, matches => \@matches } if ($top->{'score'} // 0) < $threshold;
		# Two vocabulary terms in the same app/action do not compete the way two
		# apps do: the scope is health/feel either way, and the prompt line names
		# every term the words match. A near tie is not ambiguous here.
		my $scope = &_semantic_vocabulary_scope($top);
		return { ok => 0, matches => \@matches } unless $scope;
		$scope->{'semantic'} = {
			backend => $query->{'backend'}, score => ($top->{'score'} // 0),
			id => ($top->{'id'} // ''), kind => 'vocabulary',
		};
		return $scope;
	}

	# The best action that fits the intent. A read action (or one from another
	# app) at the top is not a candidate and cannot hijack the scope.
	my $candidate;
	foreach my $row (@matches) {
		next unless &_semantic_action_matches_intent($row, $intent);
		$candidate = $row;
		last;
	}
	if ($candidate) {
		my $app = $candidate->{'app'} // '';
		my ($topic) = grep {
			!&_semantic_is_action($_)
				&& (($_->{'app'} // '') eq $app)
		} @matches;
		my $topic_score = $topic ? ($topic->{'score'} // 0) : 0;
		return { ok => 0, matches => \@matches } if ($candidate->{'score'} // 0) < $threshold;
		if ($topic && $candidate->{'score'} < $topic_score) {
			# The app's own help page is the better answer than a weak action.
			return { ok => 0, matches => \@matches } if $topic_score < $threshold;
			my $scope = &_semantic_topic_scope($topic, 'semantic');
			return { ok => 0, matches => \@matches } unless $scope;
			$scope->{'semantic'} = {
				backend => $query->{'backend'}, score => $topic_score,
				id => ($topic->{'id'} // ''), kind => ($topic->{'kind'} // ''),
			};
			return $scope;
		}
		return { ok => 0, matches => \@matches, ambiguous => 1 }
			if $topic && $candidate->{'score'} - $topic_score < $margin;
		my $scope = &_semantic_action_scope($candidate);
		return { ok => 0, matches => \@matches } unless $scope;
		$scope->{'semantic'} = {
			backend => $query->{'backend'}, score => ($candidate->{'score'} // 0),
			id => ($candidate->{'id'} // ''), kind => ($candidate->{'kind'} // ''),
		};
		return $scope;
	}

	# No action fits the intent. A mismatched action at the top falls through to
	# the best help-topic hit rather than overriding help.
	if (&_semantic_is_action($top)) {
		my @topics = grep { !&_semantic_is_action($_) } @matches;
		return { ok => 0, matches => \@matches } unless @topics;
		my $topic = $topics[0];
		my $ts = $topic->{'score'} // 0;
		my $t2 = $topics[1] ? ($topics[1]{'score'} // 0) : 0;
		return { ok => 0, matches => \@matches } if $ts < $threshold;
		return { ok => 0, matches => \@matches, ambiguous => 1 } if $ts - $t2 < $margin;
		my $scope = &_semantic_topic_scope($topic, 'semantic');
		return { ok => 0, matches => \@matches } unless $scope;
		$scope->{'semantic'} = {
			backend => $query->{'backend'}, score => $ts,
			id => ($topic->{'id'} // ''), kind => ($topic->{'kind'} // ''),
		};
		return $scope;
	}

	# The original help-topic / learned path.
	return { ok => 0, matches => \@matches } if $top->{'score'} < $threshold;
	return { ok => 0, matches => \@matches, ambiguous => 1 }
		if $top->{'score'} - $second < $margin;
	my $kind = $top->{'kind'} // '';
	my $scope;
	if ($kind eq 'learned') {
		# A learned document names an action the person already used successfully.
		# It has no help topic of its own, so the scope is the topic that owns its
		# app, with the action carried alongside for the prompt and the executor.
		my $app = $top->{'app'} // '';
		my $topic = &semantic_topic_for_app($app);
		$scope = $topic ? eval {
			&voice_funnel_scope_for($topic, { score => $top->{'score'}, why => 'semantic-learned' })
		} : undef;
		if (!(ref $scope eq 'HASH' && $scope->{'ok'})) {
			$scope = {
				ok => 1,
				id => $app,
				app => $app,
				title => ($top->{'title'} // $app),
				summary => '',
				briefing => '',
				verbs => {},
				score => $top->{'score'},
				why => 'semantic-learned',
				confidence => '',
			};
		}
		$scope->{'why'} = 'semantic-learned';
		$scope->{'learned'} = {
			action => ($top->{'action'} // ''),
			app => $app,
			score => $top->{'score'},
		};
	}
	else {
		$scope = &_semantic_topic_scope($top, 'semantic');
		return { ok => 0, matches => \@matches } unless $scope;
	}
	$scope->{'semantic'} = {
		backend => $query->{'backend'},
		score => $top->{'score'},
		id => $top->{'id'},
		kind => ($top->{'kind'} // ''),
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
	if (($index->{'backend'} // 'hashed') eq 'hashed') {
		return 1 if int($index->{'hash_version'} // 0) < $SEMANTIC_HASH_VERSION;
		return 1 if ref $index->{'vocab'} ne 'ARRAY';
	}
	elsif (&_semantic_is_nomic($index->{'model'}) && !$index->{'prefix'}) {
		return 1;
	}
	if (($index->{'backend'} // 'hashed') ne 'hashed') {
		my ($first) = grep { ref $_ eq 'HASH' } @{ ref $index->{'docs'} eq 'ARRAY' ? $index->{'docs'} : [] };
		return 1 if $first && !defined $first->{'head_words'};
	}
	my $want = &semantic_source_hash(&semantic_index_documents($opts));
	return (($index->{'source_hash'} // '') ne $want) ? 1 : 0;
}

1;

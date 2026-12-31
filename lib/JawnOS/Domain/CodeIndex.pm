package subs;

# CodeIndex — a symbol-level embedding index over the source tree, for the
# Coding agent. Separate from the Guide's help-topic index (Semantic.pm): a
# different corpus (code, not help pages), a different cadence (landed waves,
# not the catalogue), and a different consumer (the coding worker on the machine
# that owns the repo). Stored in run/code_index.db (SQLite, machine-local) and
# queried in process. It embeds through the same endpoint the Guide uses; the
# index itself never leaves this machine.

use strict;
use warnings;
use utf8;

use Digest::SHA qw(sha256_hex);
use File::Find ();
use File::Slurp ();

our $CODE_INDEX_MODEL = 'granite-embedding:278m';
# granite-embedding:278m has a 512-token context. A larger cap is silently
# truncated by the embedder (verified: words appended past ~700 tokens leave the
# cosine unchanged), so the chunk body is cut at the window. A function longer
# than the window also gets window chunks (name~2, name~3, ...) covering the
# rest of its body, so a query for its tail still finds it; the primary chunk
# keeps the exact symbol name, so read-by-symbol stays unambiguous.
our $CODE_INDEX_MAX_CHARS = 1600;
our $CODE_INDEX_WINDOW_CHARS = 1100;
our $CODE_INDEX_WINDOWS_MAX = 7;
# Bumped when the chunk text changes shape. code_index_due and the report compare
# it, so a new chunker re-chunks once (reusing the vectors it already has) instead
# of being skipped forever on an unchanged tree.
our $CODE_INDEX_CHUNKER = 7;
our $CODE_INDEX_LIMIT = 8;
our $CODE_INDEX_WORDS_MAX = 80;
# Vector/embedding and schema caches: a Coding turn can query the same text
# through the prompt block and the semantic tool, and every query would
# otherwise re-embed it and re-read the table schema.
our %CODE_INDEX_EMBED_CACHE;
my @CODE_INDEX_EMBED_CACHE_ORDER;
our $CODE_INDEX_EMBED_CACHE_MAX = 128;
our $CODE_INDEX_EMBED_CACHE_TTL = 600;
our %CODE_INDEX_SCHEMA_CACHE;
# A large corpus is narrowed to the union of its lexical and BM25 leaders
# before vectors are unpacked; a small one scores every chunk.
our $CODE_INDEX_CANDIDATE_CAP = 512;
my $CODE_INDEX_PDL;
my $CODE_INDEX_PDL_CHECKED = 0;
# The lookup ledger's connection and this minute's keys: a repeated query in
# one process reuses the handle instead of connecting twice per call.
our $CODE_INDEX_LOG_DBH;
our $CODE_INDEX_LOG_DB_PATH;
our %CODE_INDEX_LOG_SEEN;

# The coding agent's surface. A full tree is a background build; the benchmark
# and the first A/B use this scope so both sides see the same corpus. It covers
# lib/, the service scripts and the shared tools because a plain-words first ask
# lands on the Manager parts and route controllers as often as on Domain, and
# scripts/ is what the ask then runs. The engine (Rust) — the web, video, audio
# and jawnql crates under engine/ — and the app's JavaScript under public/js are
# part of the surface too: they are most of the recent growth, and a plain-words
# first ask lands there as often as on Perl. The firmware trees (jw watch, jt
# panel, jp alarm clock) and the Android app (android/, Java/Kotlin/C++) join
# them now that the app lives in this tree. Vendor and generated trees are
# pruned in code_index_chunks.
our @CODE_INDEX_DEFAULT = qw(
	lib
	perl
	scripts
	engine
	public/js
	jw
	jt
	jp
	android
);

sub code_index_path {
	my $dir = eval { &runtime_dir() };
	$dir = '.' unless defined $dir && length $dir;
	return $dir . '/code_index.db';
}

# The index for $repo: a worktree under <root>/.worktrees/<name> reads the
# index built in <root>/run, when one is there; anything else (a plain repo
# path, an unknown root, no built index) keeps the house index.
sub code_index_path_for_repo {
	my ($repo) = @_;
	$repo = '' unless defined $repo;
	$repo =~ s{/+$}{} unless $repo eq '/';
	my $root = $repo;
	$root = $1 if $repo =~ m{^(.*)/\.worktrees/[^/]+$};
	my $candidate = "$root/run/code_index.db";
	return $candidate if length $root && -f $candidate;
	return &code_index_path();
}

sub code_index_model {
	my $m = eval { &setting_grabber({ app => 'mail', setting => 'code_index_model' }) };
	return (defined $m && length $m) ? $m : $CODE_INDEX_MODEL;
}

# Off unless a person turns it on: the tool is opt-in per the Phase 6 plan, and
# the A/B toggles it. This switch governs the explicit `semantic` tool only.
sub code_index_enabled {
	my $v = eval { &setting_grabber({ app => 'mail', setting => 'coding_semantic' }) };
	return 0 unless defined $v && length $v;
	$v =~ s/^\s+|\s+$//g;
	return $v =~ /^(?:1|on|yes|true)$/i ? 1 : 0;
}

# The automatic prompt block is its own opt-in, off when unset. It was once
# gated by code_index_enabled(), which forced the person to enable a tool they
# may not want (and which the A/B showed the model never used) just to get the
# hint. A run can have the hint without the tool, or the tool without the hint.
sub code_index_prompt_enabled {
	my $v = eval { &setting_grabber({ app => 'mail', setting => 'coding_semantic_prompt' }) };
	return 0 unless defined $v && length $v;
	$v =~ s/^\s+|\s+$//g;
	return $v =~ /^(?:1|on|yes|true)$/i ? 1 : 0;
}

sub code_index_text_hash {
	my ($text) = @_;
	my $t = defined $text ? "$text" : '';
	# Digest::SHA takes bytes. A JSON-decoded claim-board job or message (and
	# a wide query) arrives as characters, so encode it to UTF-8 first; a
	# file read is already bytes and passes through unchanged.
	utf8::encode($t) if utf8::is_utf8($t);
	return sha256_hex($t);
}

# --- words ---------------------------------------------------------------
# A chunk carries a deterministic words line as well as a vector: path words,
# symbol words, doc-comment words and the body's string literals. The line is
# what the lexical half of the query score reads, and it puts the task's own
# vocabulary ("companion", "menu") into a chunk that otherwise held only the
# camelCase symbol. One splitter serves both the index and the query so the two
# sides agree on what a word is.
my %CODE_INDEX_STOP = map { $_ => 1 } qw(
	a an and are as at be but by do does for from has have if in into is it its
	of on or that the their then there these this to was were will with you your
	we our i me my he she they them his her not no can cannot
);

sub _code_index_words {
	my ($text) = @_;
	return () unless defined $text && length $text;
	my @out;
	foreach my $raw ( split /[^A-Za-z0-9_]+/, $text ) {
		next unless length $raw;
		foreach my $snake ( split /_+/, $raw ) {
			next unless length $snake;
			my @humps = split /(?<=[a-z0-9])(?=[A-Z])|(?<=[A-Z])(?=[A-Z][a-z])/, $snake;
			foreach my $part ( @humps ) {
				next unless length $part;
				my $word = lc $part;
				next if length($word) < 2;
				push @out, $word;
			}
		}
	}
	return @out;
}

# Query terms: the same split, minus a small stop list, first occurrence only.
sub _code_index_query_terms {
	my ($text) = @_;
	my %seen;
	my @terms;
	for my $word ( &_code_index_words($text) ) {
		next if $CODE_INDEX_STOP{$word};
		next if $seen{$word}++;
		push @terms, $word;
	}
	return @terms;
}

# Literals that are code or DOM plumbing, not domain vocabulary. A standalone
# one is dropped; inside a phrase ("right click") the words stay.
my %CODE_INDEX_LITERAL_NOISE = map { $_ => 1 } qw(
	div span button class role type data aria checked menuitemradio
	true false null undefined function none click
);

# Words from the body's string literals. The body here is the whole function,
# before the 1,600-char window cuts it, so a label near the end still counts.
# Keep a phrase (it has a space) or a capitalized word ("Active"); drop a lone
# lowercase identifier or class name ("menuitemradio").
sub _code_index_literal_words {
	my ($body) = @_;
	return () unless defined $body && length $body;
	my @lits;
	while ($body =~ /"([^"\n]{2,})"/g) { push @lits, $1 }
	while ($body =~ /'([^'\n]{2,})'/g) { push @lits, $1 }
	my @out;
	foreach my $lit ( @lits ) {
		my $s = $lit;
		$s =~ s/^\s+|\s+$//g;
		next unless length $s;
		next if $CODE_INDEX_LITERAL_NOISE{ lc $s };
		my $phrase = $s =~ /\s/ ? 1 : 0;
		my $capitalized = $s =~ /^[A-Z]/ ? 1 : 0;
		next unless $phrase || $capitalized;
		foreach my $word ( &_code_index_words($s) ) {
			next if $CODE_INDEX_LITERAL_NOISE{$word};
			push @out, $word;
		}
	}
	return @out;
}

# The words a chunk indexes, in priority order: the body's string literals,
# then the symbol, then the path, then the regional comment text. Deduped and
# capped. Deterministic so a rebuild reuses an unchanged chunk's vector.
sub _code_index_chunk_words {
	my ($path, $name, $kind, $regional, $body) = @_;
	my %seen;
	my @out;
	my $push = sub {
		return if @out >= $CODE_INDEX_WORDS_MAX;
		foreach my $word ( @_ ) {
			next if $seen{$word}++;
			push @out, $word;
			last if @out >= $CODE_INDEX_WORDS_MAX;
		}
	};
	$push->( &_code_index_literal_words($body) );
	$push->( &_code_index_words($name) ) if defined $name && length $name;
	$push->( &_code_index_words($path) ) if defined $path && length $path;
	$push->( &_code_index_words(join(' ', @$regional)) ) if ref $regional eq 'ARRAY' && @$regional;
	return join(' ', @out);
}

# --- chunking ---------------------------------------------------------------
# The index stores raw source text hashes, words and vectors. Outbound privacy
# filtering belongs to the embedding wire (ai_embedding_texts); filtering the
# file before chunking moved every term-dependent hash and rewrote identifiers
# whenever a filter rule changed, forcing a full re-embed for no code change.
# One primary chunk per top-level Perl sub / JS function: a header, the doc
# comment, and the body, capped - plus window chunks (name~2, ...) past the
# cap for long bodies. Pure: a path and its text in, chunk hashes out.
# Brace delta of one line with quoted strings and comments removed, so a
# nested block does not end a chunk early and a brace in a literal does not
# look like code. A multi-line block comment is rare in the chunked surface.
sub _code_index_brace_delta {
	my ($line, $is_js) = @_;
	my $s = defined $line ? $line : '';
	$s =~ s/'(?:\\.|[^'\\])*'/''/g;
	$s =~ s/"(?:\\.|[^"\\])*"/""/g;
	$s =~ s{/\*.*?\*/}{}g;
	$s =~ s{//.*$}{} if $is_js;
	$s =~ s{#.*$}{} unless $is_js;
	my $open = () = $s =~ /\{/g;
	my $close = () = $s =~ /\}/g;
	return $open - $close;
}

sub code_index_chunk_file {
	my ($path, $text) = @_;
	return [] unless defined $path && defined $text && length $text;
	my @lines = split /\n/, $text, -1;
	my @out;
	my %seen;
	my $i = 0;
	while ($i < @lines) {
		my $line = $lines[$i];
		my ($name, $kind);
		if ($path =~ /\.(?:pm|pl)$/ && $line =~ /^\s*sub\s+([A-Za-z_]\w*)/) {
			($name, $kind) = ($1, 'sub');
			# A forward declaration (`sub name;`) has no body; the eagerly
			# declared Manager helpers would otherwise fill hundreds of chunks
			# with no content. where.pl and the name map still answer them.
			if ($line =~ /^\s*sub\s+[A-Za-z_]\w*\s*(?:\([^)]*\))?\s*;/) {
				$name = undef;
				$kind = undef;
			}
		}
		elsif ($path =~ /\.(?:pm|pl)$/ && $line =~ /^\s*(?:my\s+)?\$([A-Za-z_]\w*)\s*=\s*sub\b/) {
			($name, $kind) = ($1, 'sub');
		}
		elsif ($path =~ /\.rs$/) {
			if ($line =~ /^\s*(?:pub(?:\([^)]*\))?\s+)?(?:async\s+)?(?:unsafe\s+)?(?:const\s+)?fn\s+([A-Za-z_]\w*)/) {
				($name, $kind) = ($1, 'function');
			}
			elsif ($line =~ /^\s*(?:pub(?:\([^)]*\))?\s+)?(struct|enum|trait|union|type|mod)\s+([A-Za-z_]\w*)/) {
				($name, $kind) = ($2, $1);
			}
		}
		elsif ($path =~ /\.js$/) {
			if ($line =~ /^\s*(?:export\s+)?(?:default\s+)?(?:async\s+)?function\s+([A-Za-z_\$][\w\$]*)\s*\(/) {
				($name, $kind) = ($1, 'function');
			}
			elsif ($line =~ /^\s*(?:export\s+)?(?:const|let|var)\s+([A-Za-z_\$][\w\$]*)\s*=\s*(?:async\s*)?(?:\([^)]*\)|[A-Za-z_\$][\w\$]*)\s*=>/) {
				($name, $kind) = ($1, 'function');
			}
			elsif ($line =~ /^\s*(?:static\s+)?(?:async\s+)?(?:get\s+|set\s+)?([A-Za-z_\$][\w\$]*)\s*\([^)]*\)\s*\{/
				&& $1 !~ /^(?:if|else|for|while|switch|catch|function|return|do|try|with|new|typeof)$/) {
				($name, $kind) = ($1, 'method');
			}
		}
		elsif ($path =~ /\.java$/) {
			if ($line =~ /^\s*(?:(?:public|private|protected|static|final|abstract|strictfp|sealed|non-sealed)\s+)*(?:<[^>]+>\s+)?(class|interface|enum|record)\s+([A-Za-z_]\w*)/) {
				($name, $kind) = ($2, $1 eq 'record' ? 'class' : $1);
			}
			elsif ($line =~ /^\s*(?:(?:public|private|protected|static|final|synchronized|native|abstract|strictfp|default)\s+)*(?:<[^>]+>\s+)?([\w.\[\]<>, ?]+?)\s+([A-Za-z_]\w*)\s*\(/
				&& $2 !~ /^(?:if|for|while|switch|catch|return|new|synchronized|assert|throw|throws|else|do|try|finally|instanceof|super|this)$/
				&& $1 !~ /\b(?:return|new|throw)\b/) {
				($name, $kind) = ($2, 'method');
			}
			elsif ($line =~ /^\s*(?:public|private|protected)\s+([A-Za-z_]\w*)\s*\(/) {
				($name, $kind) = ($1, 'method');
			}
		}
		elsif ($path =~ /\.kts?$/) {
			if ($line =~ /^\s*(?:(?:public|private|internal|protected|open|final|abstract|sealed|data|override|suspend|inline|enum|annotation)\s+)*(class|interface|object)\s+([A-Za-z_]\w*)/) {
				($name, $kind) = ($2, $1);
			}
			elsif ($line =~ /^\s*(?:(?:public|private|internal|protected|open|override|suspend|inline|operator|tailrec|infix|external)\s+)*fun\s+(?:<[^>]+>\s+)?(?:[A-Za-z_][\w.]*\.)?([A-Za-z_]\w*)\s*\(/) {
				($name, $kind) = ($1, 'method');
			}
		}
		elsif ($path =~ /\.(?:ino|c|cc|cpp|h|hpp)$/) {
			if ($line =~ /^\s*#\s*define\s+([A-Za-z_]\w*)/) {
				($name, $kind) = ($1, 'define');
			}
			elsif ($line =~ /^\s*(?:typedef\s+)?(?:class|struct|union|enum)\s+([A-Za-z_]\w*)/) {
				($name, $kind) = ($1, 'class');
			}
			elsif ($line =~ /^\s*namespace\s+([A-Za-z_][\w:]*)/) {
				($name, $kind) = ($1, 'namespace');
			}
			elsif ($line !~ /^\s*(?:if|for|while|switch|return|else|case|do)\b/
				&& $line =~ /^\s*(?:[\w:<>*&\[\]]+\s+)+[*&]?\s*([A-Za-z_]\w*)\s*\([^;]*\)\s*(?:const\s*)?(?:\{|\z)/
				&& $1 !~ /^(?:if|for|while|switch|catch|return|new|sizeof|else|case|do)$/) {
				($name, $kind) = ($1, 'function');
			}
			elsif ($line =~ /^\s*([A-Za-z_]\w*)\s*\(/
				&& $1 !~ /^(?:if|for|while|switch|catch|return|new|sizeof|else|case|do)$/) {
				# The JNI house style puts the return type on the previous line.
				my $prev = '';
				for (my $k = $i - 1; $k >= $i - 2 && $k >= 0; $k--) {
					next if $lines[$k] =~ /^\s*$/;
					$prev = $lines[$k];
					last;
				}
				($name, $kind) = ($1, 'function') if $prev =~ /\b(?:JNIEXPORT|JNICALL)\b/;
			}
		}
		unless (defined $name) { $i++; next; }
		my @doc;
		my $d = $i - 1;
		while ($d >= 0 && $lines[$d] =~ /^\s*(?:#|\/\/|\*|\/\*)/) {
			unshift @doc, $lines[$d];
			$d--;
		}
		# Regional comments: every comment line in the preceding ~80 lines, not
		# only the contiguous block above the declaration. A menu's doc comment
		# can sit 60 lines away; a long function with no adjacent doc still needs
		# its vocabulary. Short functions do not: a 3-line wrapper would embed
		# almost nothing but the shared words line and outrank its real caller.
		my @regional;
		my $r = $i - 1;
		my $floor = $i - 80;
		$floor = 0 if $floor < 0;
		while ($r >= $floor) {
			my $cl = $lines[$r];
			if ($cl =~ /^\s*(?:#|\/\/|\*|\/\*)/) {
				$cl =~ s{^\s*(?:\/\/+|#+|\/\*+|\*+)\s*}{};
				push @regional, $cl if length $cl;
			}
			$r--;
		}
		my $is_js = ($path =~ /\.(?:js|rs|java|kt|kts|c|cc|cpp|h|hpp|ino)$/) ? 1 : 0;
		my $open = () = $line =~ /\{/g;
		my $close = () = $line =~ /\}/g;
		my $end = $i;
		# A macro, a prototype (ends in ';') or a Kotlin expression body
		# (`fun f() = expr`) has no brace block to match.
		my $bodyless = $kind eq 'define'
			|| $line =~ /;\s*(?:\/\/.*)?$/
			|| ($path =~ /\.kts?$/ && (
				$line =~ /\)\s*(?::\s*[^=]+)?=(?:\s|\z)/
				|| ($kind =~ /^(?:class|interface|object)$/ && $line !~ /\{/)
			));
		if (!$open && $bodyless) {
			$end = $i;
		}
		elsif (!$open) {
			# A C/Java/Kotlin body may open its brace on a following line
			# (a wrapped signature), or close on a top-level `}` line.
			my $j = $i + 1;
			$j++ while $j < @lines && $lines[$j] =~ /^\s*$/;
			if ($j < @lines && $lines[$j] =~ /\{/) {
				my $depth = 0;
				my $found = 0;
				while ($j < @lines) {
					$depth += &_code_index_brace_delta($lines[$j], $is_js);
					if ($depth <= 0) { $end = $j; $found = 1; last; }
					$j++;
				}
				$end = $j if !$found && $j < @lines;
			}
			else {
				my $k = $i + 1;
				while ($k < @lines) {
					if ($lines[$k] =~ /^\}/) { $end = $k; last; }
					$k++;
				}
				$end = $k if $k < @lines;
			}
		}
		elsif ($open != $close) {
			my $depth = &_code_index_brace_delta($line, $is_js);
			my $j = $i + 1;
			my $found = 0;
			while ($j < @lines) {
				$depth += &_code_index_brace_delta($lines[$j], $is_js);
				if ($depth <= 0) { $end = $j; $found = 1; last; }
				$j++;
			}
			$end = $j if !$found && $j < @lines;
		}
		my $body = join "\n", @lines[$i .. $end];
		# A long function with no adjacent doc earns the regional harvest; a
		# short wrapper or one that already has its doc uses the adjacent doc
		# only, so it cannot rank on borrowed words.
		my $comment_src = (@doc || length($body) < 400) ? \@doc : \@regional;
		my $words = &_code_index_chunk_words($path, $name, $kind, $comment_src, $body);
		my @parts = ((length $words ? "words: $words" : ()), @doc, $body);
		# The header names the file, the kind and the symbol - never the line
		# numbers. Those live in the row's columns and are served from there; in
		# the embedded text they moved every chunk's hash whenever a line above
		# it moved, so one inserted line re-embedded every symbol below it. The
		# legacy hash keeps an index built under the old header usable: its
		# vectors are reused, not re-embedded, on the first build after the
		# change (code_index_build accepts it as the same text).
		my $head = "$path $kind $name";
		my $legacy_head = "$path:" . ($i + 1) . '-' . ($end + 1) . " $kind $name";
		my $full = join "\n", $head, @parts;
		my $chunk = substr($full, 0, $CODE_INDEX_MAX_CHARS);
		my $base = "$path#$name";
		my $id = $seen{$base}++ ? $base . ':' . ($i + 1) : $base;
		push @out, {
			id    => $id,
			path  => $path,
			name  => $name,
			kind  => $kind,
			start => $i + 1,
			end   => $end + 1,
			words => $words,
			text  => $chunk,
			legacy_hash => &code_index_text_hash(
				substr(join("\n", $legacy_head, @parts), 0, $CODE_INDEX_MAX_CHARS)),
		};
		if (length $full > $CODE_INDEX_MAX_CHARS) {
			# Window chunks over the body lines, ~$CODE_INDEX_WINDOW_CHARS
			# each: segment 1 is the primary's span, so windows start at
			# segment 2. Same words line on every window (computed from the
			# whole body), suffixed name so exactly one chunk answers to the
			# exact symbol name.
			my @blines = @lines[$i .. $end];
			my @segs;
			my ($seg_start, $seg_text) = (0, '');
			foreach my $li (0 .. $#blines) {
				if (length $seg_text
					&& length($seg_text) + length($blines[$li]) + 1 > $CODE_INDEX_WINDOW_CHARS) {
					push @segs, [$seg_start, $li - 1, $seg_text];
					$seg_start = $li;
					$seg_text = '';
				}
				$seg_text .= ($seg_text eq '' ? '' : "\n") . $blines[$li];
			}
			push @segs, [$seg_start, $#blines, $seg_text] if length $seg_text;
			foreach my $si (1 .. $#segs) {
				last if $si > $CODE_INDEX_WINDOWS_MAX;
				my ($s0, $s1, $stext) = @{ $segs[$si] };
				my @wparts = ((length $words ? "words: $words" : ()), @doc, $stext);
				my $wtxt = join "\n", $head, @wparts;
				my $wlegacy = "$path:" . ($i + $s0 + 1) . '-' . ($i + $s1 + 1) . " $kind $name";
				push @out, {
					id    => $id . '~' . ($si + 1),
					path  => $path,
					name  => $name . '~' . ($si + 1),
					kind  => $kind,
					start => $i + $s0 + 1,
					end   => $i + $s1 + 1,
					words => $words,
					text  => substr($wtxt, 0, $CODE_INDEX_MAX_CHARS),
					legacy_hash => &code_index_text_hash(
						substr(join("\n", $wlegacy, @wparts), 0, $CODE_INDEX_MAX_CHARS)),
				};
			}
		}
		# Scan the body of a type or namespace: a member method is its own
		# chunk, not hidden inside the type's range. A function skips its body.
		$i = ($kind =~ /^(?:class|interface|enum|object|namespace)$/) ? $i + 1 : $end + 1;
	}
	return \@out;
}

# --- claim-board jobs --------------------------------------------------------
# The shared job board (<git-common-dir>/agent-claims/jobs/*.json) is part of
# the corpus: an agent about to post work can ask the semantic index by meaning
# and find an existing job instead of duplicating it. One chunk per job, kind
# 'job', path 'job:<id>'. That path is not a repo file, so code_index_context
# (which reads the matched range from the repo) skips it and no file tool opens
# it; the chunk's id and name stay searchable.

sub _code_index_jobs_dir {
	my ($repo) = @_;
	return '' unless defined $repo && length $repo;
	return '' unless -e "$repo/.git";
	my $common = '';
	if (open(my $fh, '-|', 'git', '-C', $repo, 'rev-parse', '--path-format=absolute', '--git-common-dir')) {
		local $/;
		$common = <$fh> // '';
		close $fh;
	}
	$common =~ s/\s+$//;
	$common = "$repo/$common" if length $common && $common !~ m{^/};
	# A fixture or a bare .git directory that git will not answer for still has
	# its board at <repo>/.git/agent-claims/jobs.
	my @cands = grep { defined $_ && length $_ && -d "$_/agent-claims/jobs" }
		((length $common ? $common : ()), "$repo/.git");
	return '' unless @cands;
	return "$cands[0]/agent-claims/jobs";
}

# A digest of the job files by name, size and mtime; a post, take, status or
# vote rewrites a file, so the build can tell whether the job chunks changed.
sub _code_index_jobs_sig {
	my ($repo) = @_;
	my $dir = &_code_index_jobs_dir($repo);
	return 'none' unless length $dir;
	opendir(my $dh, $dir) or return 'none';
	my @names = sort grep { /^\d+\.json$/ } readdir($dh);
	closedir $dh;
	return 'none' unless @names;
	my @parts;
	for my $name (@names) {
		my @st = stat("$dir/$name");
		push @parts, $name . ':' . ($st[7] // 0) . ':' . ($st[9] // 0);
	}
	return join('|', @parts);
}

# One chunk per claim-board job: the header names the virtual path, the kind and
# the job id with its title; the words line carries the id, title, labels,
# paths, task and body so an exact id, a label or a plain-words description all
# find it. Capped at the embedder window like a symbol chunk.
sub code_index_job_chunks {
	my ($repo) = @_;
	require JSON::PP;
	my $dir = &_code_index_jobs_dir($repo);
	return [] unless length $dir;
	opendir(my $dh, $dir) or return [];
	my @names = sort grep { /^\d+\.json$/ } readdir($dh);
	closedir $dh;
	my $json = JSON::PP->new->utf8;
	my %seen_id;
	my @out;
	for my $name (@names) {
		open(my $fh, '<:raw', "$dir/$name") or next;
		local $/;
		my $raw = <$fh>;
		close $fh;
		my $j = eval { $json->decode($raw // '') };
		next unless ref $j eq 'HASH';
		my $id = defined $j->{'id'} && length $j->{'id'} ? "$j->{'id'}" : do { (my $n = $name) =~ s/\.json$//; $n };
		next unless length $id && !$seen_id{$id}++;
		my $title = defined $j->{'title'} ? "$j->{'title'}" : '';
		$title =~ s/\s+/ /g;
		$title =~ s/^\s+|\s+$//g;
		$title = substr($title, 0, 160);
		my $status = defined $j->{'status'} && length $j->{'status'} ? lc "$j->{'status'}" : 'open';
		my @labels = map { "$_" } grep { defined && !ref && length "$_" } @{ (ref $j->{'labels'} eq 'ARRAY') ? $j->{'labels'} : [] };
		my @paths = map { "$_" } grep { defined && !ref && length "$_" } @{ (ref $j->{'paths'} eq 'ARRAY') ? $j->{'paths'} : [] };
		my @deps = map { "$_" } grep { defined && !ref && length "$_" } @{ (ref $j->{'depends_on'} eq 'ARRAY') ? $j->{'depends_on'} : [] };
		my $task = defined $j->{'task'} ? "$j->{'task'}" : '';
		my $body = defined $j->{'body'} ? "$j->{'body'}" : '';
		$body =~ s/\r\n?/\n/g;
		my $path = "job:$id";
		my $cname = length $title ? "$id $title" : $id;
		my $sig = join ' ', "$id $title", $status, @labels, @paths, $task, @deps, $body;
		my (%wseen, @w);
		for my $word (&_code_index_words($sig)) {
			next if $wseen{$word}++;
			push @w, $word;
			last if @w >= $CODE_INDEX_WORDS_MAX;
		}
		my $words = join ' ', @w;
		my @meta = ('status: ' . $status);
		push @meta, 'labels: ' . join(', ', @labels) if @labels;
		push @meta, 'paths: ' . join(', ', @paths) if @paths;
		push @meta, 'task: ' . $task if length $task;
		push @meta, 'depends on: ' . join(', ', @deps) if @deps;
		push @meta, 'parent: ' . $j->{'parent_id'} if defined $j->{'parent_id'} && length $j->{'parent_id'};
		my $head = "$path job $cname";
		my @parts = ((length $words ? "words: $words" : ()), "job $id $status", @meta, $body);
		my $full = join "\n", $head, @parts;
		my $end = scalar split /\n/, $full, -1;
		push @out, {
			id    => "$path#$id",
			path  => $path,
			name  => $cname,
			kind  => 'job',
			start => 1,
			end   => $end,
			words => $words,
			text  => substr($full, 0, $CODE_INDEX_MAX_CHARS),
		};
	}
	return \@out;
}

# --- claim-board messages ----------------------------------------------------
# Agent messages (<git-common-dir>/agent-claims/messages/*.json) join the corpus
# too, so an agent can find a past note by meaning. One chunk per message, kind
# 'message', path 'msg:<id>'; the virtual path is not a repo file, so
# code_index_context skips it and `agent_claim.pl show --id <id>` reads the note.

sub _code_index_messages_dir {
	my ($repo) = @_;
	return '' unless defined $repo && length $repo;
	return '' unless -e "$repo/.git";
	my $common = '';
	if (open(my $fh, '-|', 'git', '-C', $repo, 'rev-parse', '--path-format=absolute', '--git-common-dir')) {
		local $/;
		$common = <$fh> // '';
		close $fh;
	}
	$common =~ s/\s+$//;
	$common = "$repo/$common" if length $common && $common !~ m{^/};
	my @cands = grep { defined $_ && length $_ && -d "$_/agent-claims/messages" }
		((length $common ? $common : ()), "$repo/.git");
	return '' unless @cands;
	return "$cands[0]/agent-claims/messages";
}

sub _code_index_messages_sig {
	my ($repo) = @_;
	my $dir = &_code_index_messages_dir($repo);
	return 'none' unless length $dir;
	opendir(my $dh, $dir) or return 'none';
	my @names = sort grep { /^\d+\.json$/ } readdir($dh);
	closedir $dh;
	return 'none' unless @names;
	my @parts;
	for my $name (@names) {
		my @st = stat("$dir/$name");
		push @parts, $name . ':' . ($st[7] // 0) . ':' . ($st[9] // 0);
	}
	return join('|', @parts);
}

sub code_index_message_chunks {
	my ($repo) = @_;
	require JSON::PP;
	my $dir = &_code_index_messages_dir($repo);
	return [] unless length $dir;
	opendir(my $dh, $dir) or return [];
	my @names = sort grep { /^\d+\.json$/ } readdir($dh);
	closedir $dh;
	my $json = JSON::PP->new->utf8;
	my %seen_id;
	my @out;
	for my $name (@names) {
		open(my $fh, '<:raw', "$dir/$name") or next;
		local $/;
		my $raw = <$fh>;
		close $fh;
		my $m = eval { $json->decode($raw // '') };
		next unless ref $m eq 'HASH';
		my $id = defined $m->{'id'} && length $m->{'id'} ? "$m->{'id'}" : do { (my $n = $name) =~ s/\.json$//; $n };
		next unless length $id && !$seen_id{$id}++;
		my $from = defined $m->{'from'} ? "$m->{'from'}" : '';
		my $to = defined $m->{'to'} ? "$m->{'to'}" : '';
		my $prio = defined $m->{'priority'} && length $m->{'priority'} ? lc "$m->{'priority'}" : 'normal';
		my $status = defined $m->{'status'} ? "$m->{'status'}" : '';
		my $type = defined $m->{'type'} ? "$m->{'type'}" : '';
		my $team = defined $m->{'team_id'} ? "$m->{'team_id'}" : '';
		my $corr = defined $m->{'correlation_id'} ? "$m->{'correlation_id'}" : '';
		my $reply = defined $m->{'reply_to'} ? "$m->{'reply_to'}" : '';
		my $thread = defined $m->{'thread'} ? "$m->{'thread'}" : '';
		my $when = (defined $m->{'time'} && $m->{'time'} =~ /^\d+$/) ? "$m->{'time'}" : '';
		my $text = defined $m->{'text'} ? "$m->{'text'}" : '';
		$text =~ s/\r\n?/\n/g;
		my $path = "msg:$id";
		my $cname = "$id $from -> $to";
		$cname =~ s/\s+/ /g;
		$cname =~ s/^\s+|\s+$//g;
		$cname = substr($cname, 0, 160);
		my $sig = join ' ', $id, $from, $to, $prio, $status, $type, $team, $corr, $reply, $thread, $text;
		my (%wseen, @w);
		for my $word (&_code_index_words($sig)) {
			next if $wseen{$word}++;
			push @w, $word;
			last if @w >= $CODE_INDEX_WORDS_MAX;
		}
		my $words = join ' ', @w;
		my @meta = ('priority: ' . $prio);
		push @meta, 'status: ' . $status if length $status;
		push @meta, 'type: ' . $type if length $type;
		push @meta, 'team: ' . $team if length $team;
		push @meta, 'correlation: ' . $corr if length $corr;
		push @meta, 'reply-to: ' . $reply if length $reply;
		push @meta, 'thread: ' . $thread if length $thread;
		push @meta, 'time: ' . $when if length $when;
		my $head = "$path message $cname";
		my @parts = ((length $words ? "words: $words" : ()), "from: $from", "to: $to", @meta, $text);
		my $full = join "\n", $head, @parts;
		my $end = scalar split /\n/, $full, -1;
		push @out, {
			id    => "$path#$id",
			path  => $path,
			name  => $cname,
			kind  => 'message',
			start => 1,
			end   => $end,
			words => $words,
			text  => substr($full, 0, $CODE_INDEX_MAX_CHARS),
		};
	}
	return \@out;
}

# Whether a repo-relative path holds source chunks: a supported extension,
# outside vendor/generated trees and third-party bundles, and not a firmware
# config header full of generated #defines. The walker, the source fingerprint
# and the git-diff delta share this rule so they agree on the corpus. Tests
# (src/test, androidTest) stay in the coding index: a symbol search reaches
# their helpers by meaning too.
sub _code_index_file_indexed {
	my ($rel) = @_;
	return 0 unless defined $rel && length $rel;
	return 0 if $rel =~ m{(?:^|/)(?:vendor|dos|target|node_modules|\.pio|build|\.gradle|\.cxx|externalNativeBuild|__pycache__)(?:/|\z)};
	return 0 if $rel =~ m{(?:^|/)(?:lv_conf|sdkconfig)\.h\z};
	return 0 if $rel =~ m{^(?:public/js/)?(?:jquery|jquery-ui|jquery\.ui\.touch-punch|moment|numeral)\.js$};
	return $rel =~ /\.(?:pm|pl|js|rs|java|kt|kts|c|cc|cpp|h|hpp|ino)$/ ? 1 : 0;
}

# Every chunk under the given repo paths (default: the coding surface).
sub code_index_chunks {
	my ($repo, $paths) = @_;
	$repo = &coding_repo() unless defined $repo && length $repo;
	$paths = [ @CODE_INDEX_DEFAULT ] unless ref $paths eq 'ARRAY' && @$paths;
	my @files;
	foreach my $p ( @$paths ) {
		next unless defined $p && length $p;
		my $abs = "$repo/$p";
		if (-d $abs) {
			my @found;
			File::Find::find({ no_chdir => 1, wanted => sub {
				return unless -f $File::Find::name;
				my $rel = $File::Find::name;
				$rel =~ s{^\Q$repo\E/+}{};
				return unless &_code_index_file_indexed($rel);
				push @found, $File::Find::name;
			} }, $abs);
			push @files, @found;
		}
		elsif (-f $abs) {
			push @files, $abs;
		}
	}
	my %seen;
	@files = grep { !$seen{$_}++ } @files;
	my @chunks;
	foreach my $file ( sort @files ) {
		my $rel = $file;
		$rel =~ s{^\Q$repo\E/+}{};
		my $text = eval { File::Slurp::read_file($file) } // '';
		push @chunks, @{ &code_index_chunk_file($rel, $text) };
	}
	return \@chunks;
}


# Run git with the worktree env scrubbed, capturing stdout.
sub _code_index_git_output {
	my ($repo, @args) = @_;
	local %ENV = %ENV;
	delete @ENV{qw(GIT_DIR GIT_WORK_TREE GIT_INDEX_FILE GIT_OBJECT_DIRECTORY GIT_COMMON_DIR)};
	open(my $fh, '-|', 'git', '-C', $repo, @args) or return (undef, 0);
	local $/;
	my $raw = <$fh> // '';
	close $fh;
	return ($raw, ($? == 0 ? 1 : 0));
}

# A digest of the indexed source at $commit (plus dirty/untracked/ignored
# source when the checkout itself supplies the tree). Docs, version bumps and
# files no chunk holds are absent, so a docs-only landing or an app version
# bump does not make the index due. Tests are included: they are part of the
# coding index. The walker, the delta diff and this fingerprint share
# _code_index_file_indexed so they agree on the corpus.
sub code_index_source_fingerprint {
	my ($repo, $commit, $paths) = @_;
	$repo = &coding_repo() unless defined $repo && length $repo;
	return '' unless defined $repo && length $repo && -d $repo;
	my @base = (ref $paths eq 'ARRAY' && @$paths) ? @$paths : @CODE_INDEX_DEFAULT;
	my $ref = (defined $commit && length $commit) ? $commit : &_code_index_git_ref($repo, 'HEAD');
	return '' unless length $ref;
	my ($tree_raw, $ok) = &_code_index_git_output($repo, 'ls-tree', '-r', '--full-tree', $ref, '--', @base);
	return '' unless $ok;
	my @parts;
	for my $line (split /\n/, ($tree_raw // '')) {
		my ($meta, $rel) = split /\t/, $line, 2;
		next unless defined $rel && &_code_index_file_indexed($rel);
		my (undef, $type, $sha) = split / /, ($meta // '');
		next unless defined $sha && ($type // '') eq 'blob';
		push @parts, "tree:$rel=$sha";
	}
	my $head = &_code_index_git_head($repo);
	if (length $head && $head eq $ref) {
		for my $ls ([qw(ls-files -m -d -o --exclude-standard -z)], [qw(ls-files -o -i --exclude-standard -z)]) {
			my ($raw) = &_code_index_git_output($repo, @$ls, '--', @base);
			for my $rel (split /\0/, ($raw // '')) {
				next unless length $rel && &_code_index_file_indexed($rel);
				my $abs = "$repo/$rel";
				my $content = -f $abs ? (eval { File::Slurp::read_file($abs) } // '') : 'DELETED';
				push @parts, "dirty:$rel=" . &code_index_text_hash($content);
			}
		}
	}
	@parts = sort @parts;
	return sha256_hex(join("\n", @parts));
}

# Files whose source changed between two commits, when the repo is a clean
# tree at $commit; undef means the caller must take the full walk. Used to
# chunk only the delta on a landed wave or a job/message tick.
sub _code_index_changed_paths {
	my ($repo, $base, $commit, $paths) = @_;
	return undef unless defined $base && length $base
		&& defined $commit && length $commit;
	my @base = (ref $paths eq 'ARRAY' && @$paths) ? @$paths : @CODE_INDEX_DEFAULT;
	my ($head) = &_code_index_git_output($repo, 'rev-parse', '--verify', '--quiet', 'HEAD');
	$head = defined $head ? $head : '';
	$head =~ s/\s+//g;
	return undef unless $head eq $commit;
	my ($status, $sok) = &_code_index_git_output($repo, 'status', '--porcelain', '--', @base);
	return undef unless $sok;
	return undef if defined $status && length $status;
	return [] if $base eq $commit;
	my ($raw, $ok) = &_code_index_git_output($repo,
		'diff', '--name-only', '--no-renames', '-z', $base, $commit, '--', @base);
	return undef unless $ok;
	my @changed = grep { length && &_code_index_file_indexed($_) } split /\0/, ($raw // '');
	return \@changed;
}

# Chunks for an explicit list of repo-relative files (the git-diff delta).
sub _code_index_chunks_for_paths {
	my ($repo, $files) = @_;
	my @chunks;
	for my $rel (sort grep { defined && length } @{ (ref $files eq 'ARRAY') ? $files : [] }) {
		my $abs = "$repo/$rel";
		next unless -f $abs;
		my $text = eval { File::Slurp::read_file($abs) } // '';
		push @chunks, @{ &code_index_chunk_file($rel, $text) };
	}
	return \@chunks;
}

sub _code_index_git_ref {
	my ($repo, $ref) = @_;
	return '' unless defined $repo && length $repo;
	$ref = 'HEAD' unless defined $ref && length $ref;
	my $out = '';
	if (open(my $fh, '-|', 'git', '-C', $repo, 'rev-parse', '--verify', '--quiet', $ref)) {
		local $/;
		$out = <$fh> // '';
		close $fh;
	}
	$out =~ s/\s+//g;
	return $out =~ /^[0-9a-f]{7,40}$/ ? $out : '';
}

sub _code_index_git_head {
	my ($repo) = @_;
	return &_code_index_git_ref($repo, 'HEAD');
}

# The commit the index follows. The default checkout is the primary the app
# runs (main), but the Coding agent branches from origin/working, so the index
# tracks the landed trunk instead. Another repository has no such convention
# and follows its own HEAD.
sub code_index_tracked_commit {
	my ($repo) = @_;
	$repo = &coding_repo() unless defined $repo && length $repo;
	return '' unless defined $repo && length $repo;
	my $default = eval { &subs::home('~/jawnos') } // '';
	if (!length $default || $repo ne $default) {
		return &_code_index_git_head($repo);
	}
	my $commit = &_code_index_git_ref($repo, 'origin/working');
	return length $commit ? $commit : &_code_index_git_head($repo);
}

sub _code_index_db {
	my ($path, $create) = @_;
	require DBI;
	my $dbh = DBI->connect("dbi:SQLite:dbname=$path", '', '', {
		RaiseError => 0, PrintError => 0, ReadOnly => ($create ? 0 : 1),
	});
	return undef unless $dbh;
	if ($create) {
		$dbh->do('create table if not exists chunk (id text primary key, path text, name text, kind text, start int, "end" int, words text, text_hash text, dim int, vector blob)');
		$dbh->do('create table if not exists meta (k text primary key, v text)');
		# An index built before the words column has none; add it in place. A
		# rebuild then fills it (the words line also changes the text hash, so
		# every chunk re-embeds once).
		my $cols = $dbh->selectall_arrayref('pragma table_info(chunk)', { Slice => {} }) || [];
		unless (grep { ($_->{'name'} // '') eq 'words' } @$cols) {
			$dbh->do('alter table chunk add column words text');
		}
		$dbh->do('create index if not exists idx_chunk_name on chunk(name)');
		$dbh->do('create index if not exists idx_chunk_path on chunk(path, start)');
		# The FTS5 mirror of the chunk text, for BM25 in the hybrid query. An
		# SQLite without FTS5 fails the create and is left without a mirror: the
		# query keeps its cosine+lexical score and the build records fts=0, so
		# nothing downstream treats the absence as an error.
		eval {
			$dbh->do("create virtual table if not exists chunk_fts using fts5(id, path, name, words, tokenize='unicode61')");
			1;
		};
	}
	return $dbh;
}

# Whether the FTS5 mirror exists, asked of an open handle. Read-only, so a
# missing table (an SQLite without FTS5, or an index built before the mirror)
# is a false, never an error.
sub _code_index_fts_present {
	my ($dbh) = @_;
	return 0 unless $dbh;
	my $row = $dbh->selectrow_array(
		"select 1 from sqlite_master where type = 'table' and name = 'chunk_fts'");
	return $row ? 1 : 0;
}

# Classify a read-only index handle's DBI error. A killed writer leaves a hot
# rollback journal that a read-only connection cannot replay
# (SQLITE_READONLY_RECOVERY); a live writer holds the lock (SQLITE_BUSY); a
# garbage or foreign file is NOTADB/CORRUPT. Returns '' when there is no error.
sub _code_index_error_kind {
	my ($errstr) = @_;
	$errstr = defined $errstr ? "$errstr" : '';
	return 'locked'
		if $errstr =~ /database is locked|database table is locked|database schema is locked|SQLITE_BUSY|SQLITE_LOCKED/i;
	return 'recovery'
		if $errstr =~ /readonly|read-only|recover|journal|SQLITE_READONLY/i;
	return 'corrupt'
		if $errstr =~ /malformed|not a database|SQLITE_CORRUPT|SQLITE_NOTADB/i;
	return 'error' if length $errstr;
	return '';
}

# The actionable reason an index could not be read. A stale journal is the one
# case a read-write open can fix in place, so name the recovery command; never
# report the index as empty when the read itself failed.
sub _code_index_read_error {
	my ($path, $errstr, $kind) = @_;
	$kind = &_code_index_error_kind($errstr) unless defined $kind && length $kind;
	$path = defined $path && length "$path" ? "$path" : 'run/code_index.db';
	my $hint;
	if ($kind eq 'recovery') {
		$hint = 'the code index needs journal recovery: an interrupted index write left a rollback journal that the read-only connection cannot replay; '
			. 'open it read-write once as the file owner to recover (sqlite3 "' . $path . '" "PRAGMA quick_check;"), or rebuild the index';
	}
	elsif ($kind eq 'locked') {
		$hint = 'the code index is locked by another process; try again shortly';
	}
	elsif ($kind eq 'corrupt') {
		$hint = 'the code index is corrupt or not a SQLite database; rebuild the index';
	}
	else {
		$hint = 'the code index could not be read';
	}
	my $raw = defined $errstr && length "$errstr" ? " ($errstr)" : '';
	return $hint . $raw;
}

# Replay a stale rollback journal by opening the index read-write once. SQLite
# performs the recovery itself on the first real read; we never delete the
# journal by hand (that could corrupt a live writer's database) and never create
# a missing file. Returns 1 when the index opens and reads afterwards.
sub _code_index_recover_stale_journal {
	my ($path) = @_;
	$path = '' unless defined $path;
	return 0 unless length $path && -f $path;
	require DBI;
	my $rw = DBI->connect("dbi:SQLite:dbname=$path", '', '', {
		RaiseError => 0, PrintError => 0, ReadOnly => 0,
	});
	return 0 unless $rw;
	$rw->do('PRAGMA busy_timeout=5000');
	# A real read forces hot-journal recovery and waits out a live lock; the
	# tiny meta relation exists in every index. count(meta) replays the journal
	# without scanning the whole file the way quick_check would.
	my $ok = $rw->selectrow_array('select count(*) from meta');
	$rw->disconnect;
	return defined $ok ? 1 : 0;
}

# Open the index for reading and load its meta rows. A read-only handle cannot
# replay a stale journal, so on a recovery-class error do one read-write recovery
# pass and retry. Returns ($dbh, $meta_arrayref, $error); on error $dbh is undef
# and $error is an actionable message. The initial no-handle ("not built") case
# stays with the caller so each surface keeps its own wording.
sub _code_index_probe_recover {
	my ($dbh, $path) = @_;
	my $meta = $dbh->selectall_arrayref('select k, v from meta', { Slice => {} });
	return ($dbh, $meta, undef) if defined $meta;
	my $err = $dbh->errstr;
	my $kind = &_code_index_error_kind($err);
	$dbh->disconnect;
	if ($kind eq 'recovery' && &_code_index_recover_stale_journal($path)) {
		my $dbh2 = &_code_index_db($path, 0);
		if ($dbh2) {
			my $meta2 = $dbh2->selectall_arrayref('select k, v from meta', { Slice => {} });
			return ($dbh2, $meta2, undef) if defined $meta2;
			$err = $dbh2->errstr // $err;
			$dbh2->disconnect;
		}
	}
	return (undef, undef, &_code_index_read_error($path, $err, $kind));
}

# Build or refresh the index. An unchanged chunk (same id and text hash) keeps
# its vector; only the delta is embedded.
sub code_index_build {
	my ($opts) = @_;
	$opts = {} unless ref $opts eq 'HASH';
	my $repo = defined $opts->{'repo'} && length $opts->{'repo'} ? $opts->{'repo'} : &coding_repo();
	my $model = $opts->{'model'} // &code_index_model();
	my $path = $opts->{'path'} // &code_index_path();
	# A landing-time refresh must not hold a wave on a slow model: the caller can
	# shorten both timeouts. The defaults stay the manual build's long wait.
	my $connect_timeout = int($opts->{'connect_timeout'} // 8);
	$connect_timeout = 1 if $connect_timeout < 1;
	my $request_timeout = int($opts->{'request_timeout'} // 300);
	$request_timeout = 5 if $request_timeout < 5;
	my $started = time;
	# Capture the commit before the walk. A full build can run for many minutes,
	# and the checkout may fast-forward while its vectors embed; stamping the
	# head at the end named a commit the chunks were never read at.
	my $commit = (defined $opts->{'indexed_commit'} && length $opts->{'indexed_commit'})
		? $opts->{'indexed_commit'} : &_code_index_git_head($repo);
	my $dbh = &_code_index_db($path, 1);
	return { ok => 0, error => 'could not open the index database' } unless $dbh;

	my %existing;
	my %by_hash;
	# Metadata only: loading every stored vector into Perl made a delta build
	# read the whole corpus. The vector is fetched below only for a changed row
	# that reuses an existing hash.
	my $rows = $dbh->selectall_arrayref('select id, path, name, kind, start, "end", words, text_hash, dim, length(cast(vector as blob)) as vlen from chunk', { Slice => {} });
	foreach my $row ( @{ $rows || [] } ) {
		next unless defined $row->{'vlen'} && $row->{'vlen'} > 0;
		delete $row->{'vlen'};
		$existing{ $row->{'id'} } = $row;
		$by_hash{ $row->{'text_hash'} } //= $row
			if defined $row->{'text_hash'} && length $row->{'text_hash'};
	}
	# A stored vector is only reusable for the model that made it. Without this
	# check a model swap silently kept old-model vectors; when the dimension
	# differs, code_index_query then drops every row and returns no match.
	my ($meta_model) = $dbh->selectrow_array('select v from meta where k = ?', undef, 'model');
	my $meta_commit = '';
	my $chunker_changed = 1;
	if (defined $meta_model && length $meta_model && $meta_model ne $model) {
		%existing = ();
		%by_hash = ();
	}
	else {
		($meta_commit) = $dbh->selectrow_array('select v from meta where k = ?', undef, 'indexed_commit');
		my ($meta_chunker) = $dbh->selectrow_array('select v from meta where k = ?', undef, 'chunker');
		$chunker_changed = (!defined $meta_chunker || "$meta_chunker" ne $CODE_INDEX_CHUNKER) ? 1 : 0;
	}
	my $paths_opt = (ref $opts->{'paths'} eq 'ARRAY' && @{ $opts->{'paths'} }) ? $opts->{'paths'} : undef;
	# A clean commit tree at $commit and a previous indexed commit with the same
	# model: only the files git diff names are re-chunked. Job and message chunks
	# are rebuilt from their boards below and reused by text hash; everything
	# else keeps its existing row, so a message-only tick or a docs-only landing
	# no longer walks and chunks the whole corpus.
	my $changed_paths;
	if (!$paths_opt && !$chunker_changed && defined $meta_commit && length $meta_commit) {
		$changed_paths = &_code_index_changed_paths($repo, $meta_commit, $commit, $paths_opt);
	}
	my %changed_set = ref $changed_paths eq 'ARRAY' ? map { $_ => 1 } @$changed_paths : ();
	my $chunks = ref $changed_paths eq 'ARRAY'
		? &_code_index_chunks_for_paths($repo, $changed_paths)
		: &code_index_chunks($repo, $paths_opt);
	# The job board is not a repo path; an explicit --paths narrowing samples
	# the code tree and leaves the jobs out so the sample stays comparable.
	my $job_chunks = $paths_opt ? [] : &code_index_job_chunks($repo);
	push @{$chunks}, @{$job_chunks} if ref $job_chunks eq 'ARRAY' && @{$job_chunks};
	my $msg_chunks = $paths_opt ? [] : &code_index_message_chunks($repo);
	push @{$chunks}, @{$msg_chunks} if ref $msg_chunks eq 'ARRAY' && @{$msg_chunks};
	my @kept_ids;
	if (ref $changed_paths eq 'ARRAY') {
		for my $id (keys %existing) {
			my $p = $existing{$id}{'path'} // '';
			next if $p =~ /^(?:job|msg):/;
			next if $changed_set{$p};
			push @kept_ids, $id;
		}
	}
	return { ok => 0, error => 'no chunks to index' } unless ($chunks && @$chunks) || @kept_ids;

	my (@need, @texts);
	for my $i ( 0 .. $#$chunks ) {
		my $hash = &code_index_text_hash($chunks->[$i]{'text'});
		$chunks->[$i]{'hash'} = $hash;
		my $old = $existing{ $chunks->[$i]{'id'} };
		my $legacy = $chunks->[$i]{'legacy_hash'} // '';
		# Same row with the same text is the usual case. The others are a row
		# hashed under the old line-number header (an index built before the
		# header changed shape) and a chunk of another id holding exactly this
		# text (a duplicate-named sub whose line moved, which re-keys its id).
		my $reuse;
		if ($old && ($old->{'text_hash'} // '') eq $hash) { $reuse = $old }
		elsif ($old && length $legacy && ($old->{'text_hash'} // '') eq $legacy) { $reuse = $old }
		elsif (length $legacy && $by_hash{$legacy}) { $reuse = $by_hash{$legacy} }
		else { $reuse = $by_hash{$hash} }
		if ($reuse) {
			$chunks->[$i]{'dim'} = $reuse->{'dim'};
			my $c = $chunks->[$i];
			my $same = $old
				&& ($old->{'text_hash'} // '') eq ($c->{'hash'} // '')
				&& ($old->{'path'} // '') eq ($c->{'path'} // '')
				&& ($old->{'name'} // '') eq ($c->{'name'} // '')
				&& ($old->{'kind'} // '') eq ($c->{'kind'} // '')
				&& int($old->{'start'} // 0) == int($c->{'start'} // 0)
				&& int($old->{'end'} // 0) == int($c->{'end'} // 0)
				&& ($old->{'words'} // '') eq ($c->{'words'} // '')
				&& int($old->{'dim'} // 0) == int($c->{'dim'} // 0);
			if ($same) { $chunks->[$i]{'same'} = 1 }
			else { $chunks->[$i]{'reuse_id'} = $reuse->{'id'} }
		}
		else {
			push @need, $i;
			push @texts, $chunks->[$i]{'text'};
		}
	}
	# Fetch the vector for each changed chunk that reuses an existing hash.
	{
		my %reuse_need;
		for my $i ( 0 .. $#$chunks ) {
			my $rid = $chunks->[$i]{'reuse_id'};
			push @{ $reuse_need{$rid} }, $i if defined $rid && length $rid;
		}
		my @rids = sort keys %reuse_need;
		for (my $i = 0; $i < @rids; $i += 400) {
			my $last = $i + 399 < $#rids ? $i + 399 : $#rids;
			my @slice = @rids[$i .. $last];
			my $ph = join(',', ('?') x @slice);
			my $vrows = $dbh->selectall_arrayref(
				"select id, vector from chunk where id in ($ph)", { Slice => {} }, @slice) || [];
			foreach my $vr ( @$vrows ) {
				next unless defined $vr->{'id'};
				for my $ci ( @{ $reuse_need{ $vr->{'id'} } || [] } ) {
					$chunks->[$ci]{'vector'} = $vr->{'vector'};
				}
			}
		}
	}

	my ($old_dim) = $dbh->selectrow_array('select v from meta where k = ?', undef, 'dim');
	my $dim = int($old_dim // 0);
	if (@need) {
		my $batch = int($opts->{'batch'} // 32);
		$batch = 1 if $batch < 1;
		$batch = 256 if $batch > 256;
		# Persist each batch's vectors as they land: a build killed mid-run
		# (a worker restart or the landing refresh deadline) keeps the work, and
		# the next tick reuses it instead of re-embedding from the start.
		my $save = $dbh->prepare('insert or replace into chunk (id, path, name, kind, start, "end", words, text_hash, dim, vector) values (?,?,?,?,?,?,?,?,?,?)');
		for (my $i = 0; $i < @texts; $i += $batch) {
			# A full rebuild embeds thousands of chunks; renew the resident loop's
			# lease between batches so the master does not kill it mid-build.
			&subs::subprocessor_keepalive();
			my $last = $i + $batch - 1 < $#texts ? $i + $batch - 1 : $#texts;
			my @slice = @texts[$i .. $last];
			my $emb = &_semantic_embed(\@slice, $model, {
				batch => scalar @slice,
				request_timeout => $request_timeout,
				connect_timeout => $connect_timeout,
			});
			unless (ref $emb eq 'HASH' && $emb->{'ok'}) {
				$save->finish if $save;
				$dbh->disconnect;
				return { ok => 0, error => ($emb->{'error'} // 'the embedding call failed'), path => $path };
			}
			$dim = $emb->{'dim'} // $dim;
			for my $k ( 0 .. $#slice ) {
				my $idx = $need[$i + $k];
				my @vec = map { 0 + $_ } @{ $emb->{'embeddings'}[$k] || [] };
				&_semantic_normalize(\@vec);
				$chunks->[$idx]{'vector'} = pack('f*', @vec);
				$chunks->[$idx]{'dim'} = scalar @vec;
				$dim ||= scalar @vec;
			}
			if ($save) {
				$dbh->begin_work;
				my $saved_ok = 1;
				for my $k ( 0 .. $#slice ) {
					my $c = $chunks->[$need[$i + $k]];
					unless ($save->execute($c->{'id'}, $c->{'path'}, $c->{'name'}, $c->{'kind'}, $c->{'start'}, $c->{'end'}, $c->{'words'}, $c->{'hash'}, $c->{'dim'} // 0, $c->{'vector'})) {
						$saved_ok = 0;
						last;
					}
				}
				$dbh->commit;
				if ($saved_ok) {
					# The row is persisted; do not hold every embedded vector in
					# memory through a full rebuild.
					for my $k ( 0 .. $#slice ) {
						my $c = $chunks->[$need[$i + $k]];
						$c->{'saved'} = 1;
						delete $c->{'vector'};
					}
				}
			}
			&subs::subprocessor_keepalive();
		}
		$save->finish if $save;
	}

	$dbh->begin_work;
	my $ins = $dbh->prepare('insert or replace into chunk (id, path, name, kind, start, "end", words, text_hash, dim, vector) values (?,?,?,?,?,?,?,?,?,?)');
	my $n = scalar @kept_ids;
	my (%current_ids, @changed_ids, @changed_rows, @written);
	$current_ids{$_} = 1 for @kept_ids;
	foreach my $c ( @$chunks ) {
		my $same = $c->{'same'} ? 1 : 0;
		my $saved = $c->{'saved'} ? 1 : 0;
		my $vec = $c->{'vector'};
		next unless $same || $saved || (defined $vec && length $vec);
		$current_ids{ $c->{'id'} } = 1;
		push @written, $c;
		$n++;
		next if $same;
		unless ($saved) {
			next unless defined $vec && length $vec;
			$ins->execute($c->{'id'}, $c->{'path'}, $c->{'name'}, $c->{'kind'}, $c->{'start'}, $c->{'end'}, $c->{'words'}, $c->{'hash'}, $c->{'dim'} // 0, $vec);
		}
		push @changed_ids, $c->{'id'};
		push @changed_rows, $c;
	}
	$ins->finish;
	my @removed_ids = grep { !$current_ids{$_} } keys %existing;
	if (@removed_ids) {
		my $del = $dbh->prepare('delete from chunk where id = ?');
		if ($del) {
			$del->execute($_) for @removed_ids;
			$del->finish;
		}
	}
	# The FTS5 mirror changes with the chunk rows only: delete the changed or
	# removed ids and insert the changed rows. An engine without FTS5 (no table,
	# or the mirror missing for any reason) skips it and records fts=0.
	my $fts = 0;
	if (&_code_index_fts_present($dbh)) {
		# A mirror that was created empty beside existing chunk rows (a schema
		# upgrade) gets every row inserted, not just the delta.
		my @fts_rows = @changed_rows;
		my @fts_delete = (@changed_ids, @removed_ids);
		if ($n > 0) {
			my $fts_count = $dbh->selectrow_array('select count(*) from chunk_fts') // 0;
			if ($fts_count == 0) {
				# Rebuild from every current row (kept rows included, not only the
				# delta this build wrote).
				my $all = $dbh->selectall_arrayref('select id, path, name, words from chunk', { Slice => {} }) || [];
				@fts_rows = map { { id => $_->{'id'}, path => $_->{'path'}, name => $_->{'name'}, words => $_->{'words'} } } @$all;
				@fts_delete = ();
			}
		}
		my $del_fts = $dbh->prepare('delete from chunk_fts where id = ?');
		my $ok_fts = $del_fts ? 1 : 0;
		if ($del_fts) {
			for my $id (@fts_delete) {
				unless ($del_fts->execute($id)) { $ok_fts = 0; last; }
			}
			$del_fts->finish;
		}
		my $fins = $ok_fts ? $dbh->prepare('insert into chunk_fts (id, path, name, words) values (?,?,?,?)') : undef;
		if ($fins) {
			$fts = 1;
			foreach my $c ( @fts_rows ) {
				unless ($fins->execute($c->{'id'}, $c->{'path'}, $c->{'name'}, $c->{'words'} // '')) {
					$fts = 0;
					last;
				}
			}
			$fins->finish;
		}
	}
	my $source_fp = &code_index_source_fingerprint($repo, $commit, $paths_opt);
	my %meta = (
		model => $model, count => $n, dim => $dim, repo => $repo,
		indexed_commit => $commit, built_at => &rightNow(), fts => $fts,
		chunker => $CODE_INDEX_CHUNKER,
		source_fingerprint => $source_fp,
		jobs => scalar(@{$job_chunks || []}),
		jobs_hash => &_code_index_jobs_sig($repo),
		messages => scalar(@{$msg_chunks || []}),
		messages_hash => &_code_index_messages_sig($repo),
	);
	foreach my $k ( sort keys %meta ) {
		$dbh->do('insert or replace into meta (k,v) values (?,?)', undef, $k, $meta{$k});
	}
	$dbh->commit;
	%CODE_INDEX_EMBED_CACHE = ();
	@CODE_INDEX_EMBED_CACHE_ORDER = ();
	%CODE_INDEX_SCHEMA_CACHE = ();
	$dbh->disconnect;
	return { ok => 1, path => $path, model => $model, count => $n,
		embedded => scalar @need, dim => $dim, seconds => time - $started,
		indexed_commit => $commit, fts => $fts };
}

# A working tree at $commit for a build. The primary checkout may be on another
# branch (main) while the index follows origin/working, so a detached worktree
# reads the trunk without moving that checkout. Returns ($dir, $done): $dir is
# the repo itself when it already is at the commit, and $done is a cleanup sub
# that never dies.
sub code_index_tree {
	my ($repo, $commit) = @_;
	$repo = &coding_repo() unless defined $repo && length $repo;
	my $none = sub { return 1 };
	return ($repo, $none) unless defined $commit && length $commit;
	return ($repo, $none) if &_code_index_git_head($repo) eq $commit;
	require File::Temp;
	require File::Path;
	local %ENV = %ENV;
	delete @ENV{qw(GIT_DIR GIT_WORK_TREE GIT_INDEX_FILE GIT_OBJECT_DIRECTORY GIT_COMMON_DIR)};
	my $dir = File::Temp::tempdir('jawn-code-index-XXXXXX', TMPDIR => 1, CLEANUP => 1);
	my $rc = system('git', '-C', $repo, 'worktree', 'add', '--quiet', '--detach', '--force', $dir, $commit);
	if ($rc != 0) {
		# tempdir() made the directory; git did not adopt it. No tree means no
		# build: indexing the checkout here would mislabel main as the trunk.
		eval { File::Path::remove_tree($dir) };
		return (undef, $none);
	}
	my $done = sub {
		eval { system('git', '-C', $repo, 'worktree', 'remove', '--force', $dir) };
		eval { File::Path::remove_tree($dir) };
		return 1;
	};
	return ($dir, $done);
}

# True when the index lags the commit it follows and a build is worth starting.
# A model mismatch does not count: that would throw away every vector, and a
# full re-embed belongs to a person's explicit build, not a background tick.
# The build records the commit it indexed, so a landed wave shows as a lag.
sub code_index_due {
	my ($opts) = @_;
	$opts = {} unless ref $opts eq 'HASH';
	my $repo = (defined $opts->{'repo'} && length $opts->{'repo'}) ? $opts->{'repo'} : &coding_repo();
	my $report = &code_index_report($opts);
	return 0 unless ref $report eq 'HASH' && $report->{'ok'};
	return 0 if (($report->{'model'} // '') ne &code_index_model());
	# A chunker change re-chunks once. The stored vectors are still reusable by
	# their legacy hash, so this is not a re-embed, and a slow-loop tick may do it.
	return 1 if (($report->{'chunker'} // '') ne $CODE_INDEX_CHUNKER);
	# An index built before job chunks existed (no jobs_hash) gets one rebuild
	# when the checkout has a job board, so the jobs join the corpus once; after
	# that a new or edited job file is due too (only the changed job chunks embed).
	{
		my $jobs = &_code_index_jobs_sig($repo);
		if (!defined $report->{'jobs_hash'}) {
			return 1 if $jobs ne 'none';
		}
		elsif (($report->{'jobs_hash'} // '') ne $jobs) {
			return 1;
		}
	}
	# The same for claim-board messages: an index built before message chunks
	# existed is due once a message board exists, then new or pruned notes are due.
	{
		my $msgs = &_code_index_messages_sig($repo);
		if (!defined $report->{'messages_hash'}) {
			return 1 if $msgs ne 'none';
		}
		elsif (($report->{'messages_hash'} // '') ne $msgs) {
			return 1;
		}
	}
	# A schema upgrade: rows were built before the FTS5 mirror existed, so the
	# next tick can populate it from the reused vectors (embedded=0). A build on
	# an engine without FTS5 records fts=0, so its absent mirror is expected and
	# never retriggers a rebuild.
	return 1 if ($report->{'chunks'} // 0) > 0
		&& !$report->{'fts_table'}
		&& !(defined $report->{'fts'} && $report->{'fts'} eq '0');
	my $commit = (defined $opts->{'commit'} && length $opts->{'commit'})
		? $opts->{'commit'} : &code_index_tracked_commit($repo);
	# Source fingerprint: docs, version bumps and files no chunk holds leave it
	# unchanged, so a docs-only landing or an app version bump does not trigger
	# a rebuild. Older indexes without one keep the commit check until rebuilt.
	my $fp = &code_index_source_fingerprint($repo, $commit, $opts->{'paths'});
	my $stored = (defined $report->{'source_fingerprint'} && !ref $report->{'source_fingerprint'})
		? "$report->{'source_fingerprint'}" : '';
	if (length $stored && length $fp) {
		return ($fp ne $stored) ? 1 : 0;
	}
	return (($report->{'indexed_commit'} // '') ne $commit) ? 1 : 0;
}

# Remove stale detached /tmp/jawn-code-index-* worktrees left by killed builds
# (the landing refresh deadline or a worker restart). Missing directories are
# pruned through git; existing ones older than five minutes are removed. A
# concurrent build holds the index lock, and the caller takes the lock before
# pruning, so a live build's tree is not touched.
sub _code_index_prune_temp_trees {
	my ($repo) = @_;
	$repo = &coding_repo() unless defined $repo && length $repo;
	return 0 unless defined $repo && length $repo;
	require File::Path;
	require File::Spec;
	local %ENV = %ENV;
	delete @ENV{qw(GIT_DIR GIT_WORK_TREE GIT_INDEX_FILE GIT_OBJECT_DIRECTORY GIT_COMMON_DIR)};
	my ($raw, $ok) = &_code_index_git_output($repo, 'worktree', 'list', '--porcelain');
	return 0 unless $ok;
	my $tmp = File::Spec->tmpdir();
	$tmp =~ s{/+\z}{};
	my $prefix = quotemeta($tmp) . '/jawn-code-index-[A-Za-z0-9]+';
	my @stale;
	for my $block (split /\n\n+/, ($raw // '')) {
		my ($path) = $block =~ /^worktree (.+)$/m;
		next unless defined $path && $path =~ m{^$prefix$};
		my @st = stat($path);
		if (!@st) { push @stale, $path; next; }
		next if time() - ($st[9] // 0) < 300;
		push @stale, $path;
	}
	return 0 unless @stale;
	for my $path (@stale) {
		eval { system('git', '-C', $repo, 'worktree', 'remove', '--force', $path) };
		eval { File::Path::remove_tree($path) };
	}
	eval { system('git', '-C', $repo, 'worktree', 'prune') };
	return scalar @stale;
}

# The slow-loop tick: build when the tracked trunk moved. The lock is
# non-blocking so a build already running — a previous tick, or a landing-time
# refresh — is left alone; the build is incremental, so a failed attempt is
# cheap to retry. Never dies.
sub code_index_tick {
	my ($opts) = @_;
	$opts = {} unless ref $opts eq 'HASH';
	my $repo = (defined $opts->{'repo'} && length $opts->{'repo'}) ? $opts->{'repo'} : &coding_repo();
	my $commit = (defined $opts->{'commit'} && length $opts->{'commit'})
		? $opts->{'commit'} : &code_index_tracked_commit($repo);
	return 0 unless length $commit;
	return 0 unless &code_index_due({ %$opts, repo => $repo, commit => $commit });
	my $path = (defined $opts->{'path'} && length $opts->{'path'}) ? $opts->{'path'} : &code_index_path();
	require File::Basename;
	my $lock_path = File::Basename::dirname($path) . '/code_index.lock';
	require Fcntl;
	my $lock;
	unless (open($lock, '>>', $lock_path)) { return 0; }
	unless (flock($lock, Fcntl::LOCK_EX() | Fcntl::LOCK_NB())) {
		close($lock);
		return 0;
	}
	&_code_index_prune_temp_trees($repo);
	my ($tree, $done) = &code_index_tree($repo, $commit);
	unless (defined $tree && length $tree) {
		eval { flock($lock, Fcntl::LOCK_UN()) };
		close($lock);
		return 0;
	}
	my %build = (
		repo => $tree, model => &code_index_model(), indexed_commit => $commit,
	);
	foreach my $k (qw(paths batch request_timeout connect_timeout)) {
		$build{$k} = $opts->{$k} if defined $opts->{$k};
	}
	my $built;
	{
		# A landing refresh kills the child after its deadline; clean up the
		# detached tree and unlock instead of leaking them into the next build.
		local $SIG{'TERM'} = sub {
			eval { $done->() };
			eval { flock($lock, Fcntl::LOCK_UN()) };
			close($lock);
			exit 1;
		};
		local $SIG{'INT'} = $SIG{'TERM'};
		$built = eval { &code_index_build(\%build) };
		$done->();
	}
	my $ok = (ref $built eq 'HASH' && $built->{'ok'}) ? 1 : 0;
	eval { flock($lock, Fcntl::LOCK_UN()) };
	close($lock);
	return $ok;
}

# The task prose minus its meta instructions: sentence by sentence, drop the
# ones that tell the agent how to work ("add a test", "do not commit") and keep
# the substantive description. Falls back to the whole text if nothing is left,
# and caps at ~400 chars (the embedder's window is small and the tail is lost).
my @CODE_INDEX_META_PREFIXES = (
	'add a test', 'do not commit', 'stop when', 'say done',
	'update the help topic', 'make sure',
);

sub _code_index_query_text {
	my ($text) = @_;
	return '' unless defined $text && length $text;
	my $clean = $text;
	$clean =~ s/\r//g;
	my @keep;
	foreach my $sentence ( split /(?<=[.!?])\s+|\n+/, $clean ) {
		my $s = $sentence;
		$s =~ s/^\s+|\s+$//g;
		next unless length $s;
		my $lc = lc $s;
		my $meta = 0;
		foreach my $prefix ( @CODE_INDEX_META_PREFIXES ) {
			if (index($lc, $prefix) == 0) { $meta = 1; last }
		}
		next if $meta;
		push @keep, $s;
	}
	my $out = join(' ', @keep);
	$out = $clean unless length $out;
	$out =~ s/\s+/ /g;
	$out =~ s/^\s+|\s+$//g;
	$out = substr($out, 0, 400);
	$out =~ s/\s+$//;
	return $out;
}

# The lexical half of the hybrid score: the share of the query terms a chunk's
# own words, path or symbol name contain. 0..1, so the combined score can be
# 0.75*cosine + 0.25*this.
#
# The chunk's stored words are already the normalised space-separated tokens
# _code_index_words emits, so only the path and symbol need splitting. Testing
# each term as a space-delimited token avoids building a per-row hash of every
# word across the corpus, which was a third of a semantic query's wall time.
sub _code_index_lexical_score {
	my ($terms, $words, $path, $name, $cache) = @_;
	return 0 unless ref $terms eq 'ARRAY' && @$terms;
	my $w = defined $words ? "$words" : '';
	$w = join(' ', &_code_index_words($w)) if $w =~ /[^a-z0-9 ]/;
	my $pn;
	if (ref $cache eq 'HASH') {
		my $pk = (defined $path ? $path : '') . "\x1f" . (defined $name ? $name : '');
		$pn = $cache->{$pk};
		unless (defined $pn) {
			$pn = join(' ', &_code_index_words(join(' ',
				map { defined $_ ? "$_" : '' } ($path, $name))));
			$cache->{$pk} = $pn;
		}
	}
	else {
		$pn = join(' ', &_code_index_words(join(' ',
			map { defined $_ ? "$_" : '' } ($path, $name))));
	}
	my $w_hay = ' ' . $w . ' ';
	my $pn_hay = ' ' . $pn . ' ';
	my ($matched, $pn_matched) = (0, 0);
	foreach my $term ( @$terms ) {
		next unless defined $term && !ref $term && length $term;
		my $needle = " $term ";
		my $inw = index($w_hay, $needle) >= 0 ? 1 : 0;
		my $inp = index($pn_hay, $needle) >= 0 ? 1 : 0;
		$matched++ if $inw || $inp;
		$pn_matched++ if $inp;
	}
	return 0 unless $matched;
	my $base = $matched / scalar @$terms;
	my $boost = $pn_matched / scalar @$terms;
	# A term in the symbol name or path is more specific than one loose in the
	# body, so matching there lifts the component without changing its 0..1 range.
	return $base + (1 - $base) * 0.15 * $boost;
}

# An FTS5 MATCH string from the query terms: each term quoted, OR-joined. The
# words splitter already yields lowercase alnum/underscore tokens, so no FTS
# syntax survives; the guard filters defensively anyway. Empty when no term is
# left, which makes the query keep its cosine+lexical score.
sub _code_index_fts_match {
	my ($terms) = @_;
	return '' unless ref $terms eq 'ARRAY' && @$terms;
	my %seen;
	my @quoted;
	foreach my $term ( @$terms ) {
		next unless defined $term && !ref $term;
		next unless $term =~ /^[A-Za-z0-9_]+$/;
		next if length $term < 2;
		next if $seen{$term}++;
		push @quoted, '"' . $term . '"';
	}
	return join(' OR ', @quoted);
}

sub _code_index_text_utf8 {
	my ($text) = @_;
	return '' unless defined $text;
	return $text if utf8::is_utf8($text);
	require Encode;
	my $copy = $text;
	return $text if eval { Encode::decode('UTF-8', $copy, Encode::FB_CROAK()); 1 };
	my $decoded = Encode::decode('UTF-8', $text, Encode::FB_DEFAULT());
	return Encode::encode('UTF-8', $decoded);
}

sub _code_index_proc_cmdline {
	my ($pid) = @_;
	return '' unless $pid && $pid > 1 && open(my $fh, '<', "/proc/$pid/cmdline");
	local $/;
	my $cmd = <$fh> // '';
	close $fh;
	$cmd =~ s/\0/ /g;
	$cmd =~ s/\s+/ /g;
	$cmd =~ s/^\s+|\s+$//g;
	return $cmd;
}

sub _code_index_proc_ppid {
	my ($pid) = @_;
	return 0 unless $pid && $pid > 1 && open(my $fh, '<', "/proc/$pid/stat");
	local $/;
	my $stat = <$fh> // '';
	close $fh;
	return ($stat =~ /^\d+\s+\(.*\)\s+\S+\s+(\d+)/) ? $1 : 0;
}

sub _code_index_proc_chain {
	my $pid = getppid();
	my @chain;
	for (1 .. 5) {
		last unless $pid && $pid > 1;
		my $cmd = &_code_index_proc_cmdline($pid);
		push @chain, $cmd if length $cmd;
		$pid = &_code_index_proc_ppid($pid);
	}
	return @chain;
}

my @CODE_INDEX_AGENT_PATTERNS = (
	[ qr/agent_write_mcp\.pl/i, 'mcp' ],
	[ qr/opencode(?:-pty)?/i, 'opencode' ],
	[ qr/command[-_ ]?code/i, 'command-code' ],
	# The editor's remote terminal tool (Zed over SSH) runs commands through a
	# shell shaped `/bin/sh -i -c exec </dev/null ...` under sshd-session. The
	# editor lives on the client, so no ancestor process names it; the shell
	# command line does, even though TERM may be set.
	[ qr{^(?:/bin/)?sh\s+-i\s+-c\s+exec\s+</dev/null\b}, 'zed' ],
	[ qr/(?:^|[\/\s])(claude|codex|aider|gemini|cursor-agent|goose)(?:\b|[\/\s])/i, '' ],
);

# Which caller asked for this semantic query: the same rule the locator ledger
# uses, so the two tables can be read together. An explicit option or
# JAWNOS_AGENT wins; otherwise the process ancestry names a known agent, a tty
# or terminal is a person, and a Manager/President child is the app.
sub _code_index_caller {
	my ($opts) = @_;
	$opts = {} unless ref $opts eq 'HASH';
	my $opt_origin = defined $opts->{'origin'} ? "$opts->{'origin'}" : '';
	$opt_origin =~ s/^\s+|\s+$//g;
	my $opt_agent = defined $opts->{'agent'} ? "$opts->{'agent'}" : '';
	$opt_agent =~ s/^\s+|\s+$//g;
	my $env_agent = $ENV{'JAWNOS_AGENT'} // '';
	$env_agent =~ s/^\s+|\s+$//g;
	my $forced = $ENV{'JAWNOS_ORIGIN'} // '';
	$forced =~ s/^\s+|\s+$//g;
	my $label = length $opt_agent ? $opt_agent : (length $env_agent ? $env_agent : '');
	if ($opt_origin =~ /^(?:agent|human|system|other)$/i) {
		return (lc $opt_origin, substr($label, 0, 80));
	}
	if ($forced =~ /^(?:agent|human|system|other)$/i) {
		return (lc $forced, substr($label, 0, 80));
	}
	if (length $env_agent) {
		return ('agent', substr($env_agent, 0, 80));
	}
	if (length $opt_agent) {
		return ('agent', substr($opt_agent, 0, 80));
	}
	my @chain = &_code_index_proc_chain();
	for my $cmd (@chain) {
		for my $rule (@CODE_INDEX_AGENT_PATTERNS) {
			my ($re, $pat_label) = @$rule;
			next unless $cmd =~ $re;
			return ('agent', $pat_label) if length $pat_label;
			return ('agent', substr(lc $1, 0, 80));
		}
	}
	my $term = $ENV{'TERM_PROGRAM'} // $ENV{'TERM'} // '';
	return ('human', '') if -t STDIN || -t STDOUT || -t STDERR || length $term;
	return ('system', '') if grep { /President\.pl|Manager\.pl/ } @chain;
	return ('other', '');
}

sub _code_index_ledger_db {
	my ($opts) = @_;
	if (ref $opts eq 'HASH' && defined $opts->{'log_db'} && length $opts->{'log_db'}) {
		return $opts->{'log_db'};
	}
	if (defined $ENV{'JAWNOS_WHERE_DB'} && length $ENV{'JAWNOS_WHERE_DB'}) {
		return $ENV{'JAWNOS_WHERE_DB'};
	}
	my $root = eval { &subs::home('~/jawnos') };
	$root = '.' unless defined $root && length $root;
	return "$root/database/jawnos.db";
}

sub _code_index_log_query {
	my ($text, $opts, $result) = @_;
	return 0 if $ENV{'JAWNOS_CODE_INDEX_LOG_OFF'};
	return 0 if ref $opts eq 'HASH' && defined $opts->{'log'} && !$opts->{'log'};
	return 0 unless defined $text && length $text;
	my $db = &_code_index_ledger_db($opts);
	return 0 unless defined $db && length $db && -f $db;
	my $ok = eval {
		require DBI;
		require Sys::Hostname;
		require POSIX;
		require JSON::PP;
		require Cwd;
		my $dbh = $CODE_INDEX_LOG_DBH;
		if (!$dbh || ($CODE_INDEX_LOG_DB_PATH // '') ne $db || !eval { $dbh->ping }) {
			eval { $CODE_INDEX_LOG_DBH->disconnect } if $CODE_INDEX_LOG_DBH;
			$dbh = DBI->connect("dbi:SQLite:dbname=$db", '', '', {
				RaiseError => 0, PrintError => 0, AutoCommit => 1,
				sqlite_busy_timeout => 2000,
			}) or die "connect\n";
			$CODE_INDEX_LOG_DBH = $dbh;
			$CODE_INDEX_LOG_DB_PATH = $db;
		}
		my @chain = &_code_index_proc_chain();
		my ($origin, $agent) = &_code_index_caller($opts);
		my $now    = time() * 1000;
		my $minute = POSIX::strftime('%Y-%m-%d %H:%M', localtime);
		my $uuid   = sprintf('%d-%d-%d', time, $$, int(rand(1_000_000)));
		my $query = &_code_index_text_utf8($text);
		$query =~ s/[\x00-\x1f]+/ /g;
		$query = substr($query, 0, 400);
		my $matches = (ref $result eq 'HASH' && $result->{'ok'} && ref $result->{'matches'} eq 'ARRAY')
			? scalar @{ $result->{'matches'} } : 0;
		my $model = (ref $result eq 'HASH' && defined $result->{'model'})
			? substr(&_code_index_text_utf8($result->{'model'}), 0, 100) : '';
		my $log_key = join("\x1f", $minute, $origin, $agent, $query, $matches, $model);
		%CODE_INDEX_LOG_SEEN = () if keys %CODE_INDEX_LOG_SEEN >= 512;
		return 1 if $CODE_INDEX_LOG_SEEN{$log_key}++;
		my $context = {
			cwd         => substr(&_code_index_text_utf8(eval { Cwd::getcwd() } // ($ENV{'PWD'} // '')), 0, 300),
			parent      => substr(&_code_index_text_utf8($chain[0] // ''), 0, 300),
			grandparent => substr(&_code_index_text_utf8($chain[1] // ''), 0, 300),
			term        => substr(&_code_index_text_utf8($ENV{'TERM_PROGRAM'} // $ENV{'TERM'} // ''), 0, 80),
			origin      => $origin,
			agent       => substr(&_code_index_text_utf8($agent), 0, 80),
			mode        => 'semantic',
		};
		$dbh->do(
			'insert into code_index_calls (uuid, machine, minute, query, matches, model, context, ost, server_time) values (?,?,?,?,?,?,?,?,?)',
			undef, $uuid, Sys::Hostname::hostname(), $minute, $query, $matches + 0, $model,
			JSON::PP->new->canonical->encode($context), $now, $now,
		);
		1;
	};
	return $ok ? 1 : 0;
}

sub _code_index_query_finish {
	my ($text, $opts, $result) = @_;
	&_code_index_log_query($text, $opts, $result);
	return $result;
}

# Normalise one repo path for the semantic query's path filter: trim spaces, a
# leading './' or '/', a '.worktrees/<name>/' prefix and trailing '/'.
sub _code_index_filter_path {
	my ($p) = @_;
	return '' unless defined $p && !ref $p;
	$p = "$p";
	$p =~ s/^\s+|\s+$//g;
	$p =~ s{^\./}{};
	$p =~ s{^/+}{};
	$p =~ s{^\.worktrees/[^/]+/+}{};
	$p =~ s{/+$}{};
	return $p;
}

# Query-time helpers: schema flags cached by the db file's shape, an embedding
# cache keyed on model and text, and an optional PDL matrix product for the
# cosine scan.
sub _code_index_pdl_available {
	return $CODE_INDEX_PDL ? 1 : 0 if $CODE_INDEX_PDL_CHECKED;
	$CODE_INDEX_PDL_CHECKED = 1;
	$CODE_INDEX_PDL = eval { require PDL; PDL->import; 1 } ? 1 : 0;
	return $CODE_INDEX_PDL ? 1 : 0;
}

sub _code_index_schema {
	my ($dbh, $path) = @_;
	my @st = stat($path);
	my @wst = stat("$path-wal");
	my $key = join(':', $path, $st[9] // 0, $st[7] // 0, $wst[9] // 0, $wst[7] // 0);
	my $hit = $CODE_INDEX_SCHEMA_CACHE{$key};
	return $hit if ref $hit eq 'HASH';
	my $cols = $dbh->selectall_arrayref('pragma table_info(chunk)', { Slice => {} }) || [];
	my $has_words = grep { ($_->{'name'} // '') eq 'words' } @$cols;
	my $schema = {
		has_words => ($has_words ? 1 : 0),
		fts => &_code_index_fts_present($dbh),
	};
	%CODE_INDEX_SCHEMA_CACHE = () if keys %CODE_INDEX_SCHEMA_CACHE >= 8;
	$CODE_INDEX_SCHEMA_CACHE{$key} = $schema;
	return $schema;
}

sub _code_index_embed_cached {
	my ($texts, $model, $opts) = @_;
	$texts = [] unless ref $texts eq 'ARRAY';
	return &_semantic_embed($texts, $model, $opts) unless @{$texts};
	my $m = (defined $model && length $model) ? $model : &code_index_model();
	my ($now, $ttl) = (time(), $CODE_INDEX_EMBED_CACHE_TTL);
	my (@out, @miss_idx, @miss_texts, @miss_key);
	for my $i (0 .. $#{$texts}) {
		my $raw = defined $texts->[$i] ? "$texts->[$i]" : '';
		my $key = $m . "\x1f" . &code_index_text_hash($raw);
		my $hit = $CODE_INDEX_EMBED_CACHE{$key};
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
			$CODE_INDEX_EMBED_CACHE{ $miss_key[$j] } = { at => $now, vector => [ map { 0 + $_ } @{$vec} ] };
			push @CODE_INDEX_EMBED_CACHE_ORDER, $miss_key[$j];
			while (@CODE_INDEX_EMBED_CACHE_ORDER > $CODE_INDEX_EMBED_CACHE_MAX) {
				my $old = shift @CODE_INDEX_EMBED_CACHE_ORDER;
				delete $CODE_INDEX_EMBED_CACHE{$old} if defined $old;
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

# Decode stored vector BLOBs at the query seam. Legacy rows are pack('f*')
# floats; JQV1 wraps the landed QuantizedVector min/step/int8-code layout.
# A malformed envelope returns no vector so lexical/BM25 scoring continues.
our $CODE_INDEX_DECODE_VECTOR_BLOB = sub {
    my ($blob) = @_;
    return () unless defined $blob && !ref $blob && length $blob;
    if ($blob =~ /\AJQV1/s) {
        my $body = substr($blob, 4);
        return () if length($body) < 8;
        my ($min, $step) = unpack('f< f<', substr($body, 0, 8));
        my @codes = unpack('c*', substr($body, 8));
        return () unless @codes;
        return map { $min + ($_ + 128) * $step } @codes;
    }
    return unpack('f*', $blob);
};

sub code_index_query {
	my ($text, $opts) = @_;
	$opts = {} unless ref $opts eq 'HASH';
	$text = '' unless defined $text;
	$text =~ s/^\s+|\s+$//g;
	return { ok => 0, error => 'no query' } unless length $text;
	my $path = $opts->{'path'} // &code_index_path();
	my $dbh0 = &_code_index_db($path, 0);
	return &_code_index_query_finish($text, $opts, { ok => 0, error => 'the code index is not built' }) unless $dbh0;
	my ($dbh, $meta, $open_error) = &_code_index_probe_recover($dbh0, $path);
	return &_code_index_query_finish($text, $opts, { ok => 0, error => $open_error }) if $open_error;
	my %m = map { $_->{'k'} => $_->{'v'} } @{ $meta || [] };
	my $model = $m{'model'} // &code_index_model();
	my $limit = int($opts->{'limit'} // $CODE_INDEX_LIMIT);
	$limit = 1 if $limit < 1;
	$limit = 20 if $limit > 20;
	my $min_score = defined $opts->{'min_score'} ? $opts->{'min_score'} + 0 : 0;
	# A DB built before the words column has none; query it without rather than
	# fail. The next build adds and fills it. The schema and FTS flags are cached
	# by the db file's shape instead of asked every query.
	my $schema = &_code_index_schema($dbh, $path);
	my $has_words = $schema->{'has_words'};
	my @filters;
	if (ref $opts->{'paths'} eq 'ARRAY') {
		foreach my $fp ( @{ $opts->{'paths'} } ) {
			my $f = &_code_index_filter_path($fp);
			push @filters, $f if length $f;
		}
	}
	my ($where, @bind) = ('', ());
	if (@filters) {
		$where = ' where ('
			. join(' or ', map { "path = ? or path like ? escape '\\'" } @filters)
			. ')';
		foreach my $f (@filters) {
			(my $esc = $f) =~ s/([\\%_])/\\$1/g;
			push @bind, $f, "$esc/%";
		}
	}
	my $sql = 'select id, path, name, kind, start, "end"' . ($has_words ? ', words' : '')
		. ', dim from chunk' . $where;
	my $rows = $dbh->selectall_arrayref($sql, { Slice => {} }, @bind);
	if (!defined $rows) {
		my $err = $dbh->errstr;
		$dbh->disconnect;
		return &_code_index_query_finish($text, $opts, {
			ok => 0, model => $model,
			error => &_code_index_read_error($path, $err, &_code_index_error_kind($err)),
		});
	}
	$rows = [] unless ref $rows eq 'ARRAY';
	unless (@$rows) {
		$dbh->disconnect;
		return @filters
			? &_code_index_query_finish($text, $opts, { ok => 1, model => $model, matches => [] })
			: &_code_index_query_finish($text, $opts, { ok => 0, error => 'the code index is empty' });
	}
	# Embed the substantive prose, not the whole task: a sentence that says
	# "add a test" or "do not commit" is not a description of the code.
	my $query_text = &_code_index_query_text($text);
	my @terms = &_code_index_query_terms($query_text);
	# BM25 candidates from the FTS5 mirror, when it exists. The raw score is
	# -bm25 (higher is better); it is normalised to 0..1 below. A missing table
	# or an empty match keeps the cosine+lexical fallback.
	my %bm25;
	my $fts_match = '';
	if ($schema->{'fts'}) {
		$fts_match = &_code_index_fts_match(\@terms);
		if (length $fts_match) {
			my $frows = $dbh->selectall_arrayref(
				'select id, bm25(chunk_fts) as rank from chunk_fts where chunk_fts match ?',
				{ Slice => {} }, $fts_match) || [];
			foreach my $f ( @$frows ) {
				next unless defined $f->{'id'} && defined $f->{'rank'};
				my $v = -$f->{'rank'};
				$bm25{ $f->{'id'} } = $v
					if !exists $bm25{ $f->{'id'} } || $v > $bm25{ $f->{'id'} };
			}
		}
	}
	my $hybrid = length $fts_match ? 1 : 0;
	# IDF-weighted lexical analysis over the rows in this query's set. A term
	# that appears in few chunks weighs more than a common one, and each row
	# keeps the matched term indexes for its score.
	my %lex_cache;
	my $nrows = scalar @$rows;
	my @qterms = grep { defined $_ && !ref $_ && length $_ } @terms;
	my @df = (0) x scalar @qterms;
	foreach my $row ( @$rows ) {
		my $w = defined $row->{'words'} ? "$row->{'words'}" : '';
		$w = join(' ', &_code_index_words($w)) if $w =~ /[^a-z0-9 ]/;
		my $pk = (defined $row->{'path'} ? $row->{'path'} : '') . "\x1f"
			. (defined $row->{'name'} ? $row->{'name'} : '');
		my $pn = $lex_cache{$pk};
		unless (defined $pn) {
			$pn = join(' ', &_code_index_words(join(' ',
				map { defined $_ ? "$_" : '' } ($row->{'path'}, $row->{'name'}))));
			$lex_cache{$pk} = $pn;
		}
		# One haystack: path/name first, then words; the match position says
		# whether the term came from the symbol/path (the stronger signal).
		my $hay = ' ' . $pn . ' ' . $w . ' ';
		my $pn_end = length($pn) + 2;
		my (@hits, $pn_hits);
		$pn_hits = 0;
		for my $ti (0 .. $#qterms) {
			my $pos = index($hay, " $qterms[$ti] ");
			next if $pos < 0;
			push @hits, $ti;
			$df[$ti]++;
			$pn_hits++ if $pos < $pn_end;
		}
		$row->{'__hits'} = \@hits;
		$row->{'__pn_hits'} = $pn_hits;
	}
	my @idf = map {
		$df[$_] > 0
			? log(1 + ($nrows - $df[$_] + 0.5) / ($df[$_] + 0.5))
			: 0
	} 0 .. $#qterms;
	my $idf_total = 0;
	$idf_total += $_ for @idf;
	my $lex_signal = $idf_total > 0 ? 1 : 0;
	my $term_count = scalar @qterms;
	foreach my $row ( @$rows ) {
		my $sum = 0;
		$sum += $idf[$_] for @{ $row->{'__hits'} || [] };
		my $base = $idf_total > 0 ? $sum / $idf_total : 0;
		my $pn_share = ($term_count > 0) ? (($row->{'__pn_hits'} // 0) / $term_count) : 0;
		$row->{'__lex'} = $base > 0 ? $base + (1 - $base) * 0.15 * $pn_share : 0;
	}

	# Per-signal ranks: lexical (IDF-weighted, only matching rows), BM25 (only
	# matched rows), and cosine (over the candidate set). Ranks are fused by
	# reciprocal rank fusion, then normalised to 0..1.
	my @lex_order = sort {
		($rows->[$b]{'__lex'} // 0) <=> ($rows->[$a]{'__lex'} // 0)
			|| ($rows->[$a]{'id'} // '') cmp ($rows->[$b]{'id'} // '')
	} grep { ($rows->[$_]{'__lex'} // 0) > 0 } 0 .. $#$rows;
	my %lex_rank;
	{
		my ($last, $last_rank);
		for my $i (0 .. $#lex_order) {
			my $r = $lex_order[$i];
			my $v = $rows->[$r]{'__lex'} // 0;
			if (defined $last && abs($v - $last) <= 1e-9) {
				$lex_rank{ $rows->[$r]{'id'} } = $last_rank;
			}
			else {
				$lex_rank{ $rows->[$r]{'id'} } = $i;
				$last_rank = $i;
				$last = $v;
			}
		}
	}
	my @bm_order = sort {
		($bm25{ $rows->[$b]{'id'} } // -1) <=> ($bm25{ $rows->[$a]{'id'} } // -1)
			|| ($rows->[$a]{'id'} // '') cmp ($rows->[$b]{'id'} // '')
	} grep { exists $bm25{ $rows->[$_]{'id'} } } 0 .. $#$rows;
	my %bm_rank;
	{
		my ($last, $last_rank);
		for my $i (0 .. $#bm_order) {
			my $r = $bm_order[$i];
			my $v = $bm25{ $rows->[$r]{'id'} } // 0;
			if (defined $last && abs($v - $last) <= 1e-9) {
				$bm_rank{ $rows->[$r]{'id'} } = $last_rank;
			}
			else {
				$bm_rank{ $rows->[$r]{'id'} } = $i;
				$last_rank = $i;
				$last = $v;
			}
		}
	}

	# On a large corpus, score vectors only for the lexical and BM25 leaders;
	# a small corpus is scanned whole.
	my @cand;
	if (@$rows > $CODE_INDEX_CANDIDATE_CAP && ($lex_signal || @bm_order)) {
		my $half = int($CODE_INDEX_CANDIDATE_CAP / 2);
		$half = 1 if $half < 1;
		my %seen;
		my $lex_last = $#lex_order < $half - 1 ? $#lex_order : $half - 1;
		if ($lex_last >= 0) {
			foreach my $i ( @lex_order[0 .. $lex_last] ) {
				next unless defined $i;
				push @cand, $rows->[$i] unless $seen{$i}++;
			}
		}
		my $bm_last = $#bm_order < $half - 1 ? $#bm_order : $half - 1;
		if ($bm_last >= 0) {
			foreach my $i ( @bm_order[0 .. $bm_last] ) {
				next unless defined $i;
				push @cand, $rows->[$i] unless $seen{$i}++;
			}
		}
	}
	else {
		@cand = @$rows;
	}
	# Fetch vectors only for the candidates; a large index otherwise loaded
	# every chunk's blob before the cap could discard it.
	my %vec_by_id;
	{
		my (%seen, @ids);
		for my $row ( @cand ) {
			my $id = $row->{'id'};
			next unless defined $id && length $id && !$seen{$id}++;
			push @ids, $id;
		}
		for (my $i = 0; $i < @ids; $i += 400) {
			my $last = $i + 399 < $#ids ? $i + 399 : $#ids;
			my @slice = @ids[$i .. $last];
			my $ph = join(',', ('?') x @slice);
			my $vrows = $dbh->selectall_arrayref(
				"select id, vector from chunk where id in ($ph)", { Slice => {} }, @slice) || [];
			foreach my $vr ( @$vrows ) {
				next unless defined $vr->{'id'};
				$vec_by_id{ $vr->{'id'} } = $vr->{'vector'};
			}
		}
	}
	$dbh->disconnect;
	my $emb = &_code_index_embed_cached([$query_text], $model, { batch => 1, request_timeout => 30, connect_timeout => 8 });
	return &_code_index_query_finish($text, $opts, { ok => 0, error => ($emb->{'error'} // 'the embedding call failed'), model => $model })
		unless ref $emb eq 'HASH' && $emb->{'ok'};
	my @query = map { 0 + $_ } @{ $emb->{'embeddings'}[0] || [] };
	return &_code_index_query_finish($text, $opts, { ok => 0, error => 'the query embedding is empty', model => $model }) unless @query;
	&_semantic_normalize(\@query);
	# Unpack and score only the candidates; PDL does the matrix product when it
	# is installed, the pure-Perl loop is the same arithmetic.
	my @valid;
	foreach my $row ( @cand ) {
		my @vec = $CODE_INDEX_DECODE_VECTOR_BLOB->($vec_by_id{ $row->{'id'} } // '');
		next unless @vec && @vec == @query;
		push @valid, [ $row, \@vec ];
	}
	my @dots;
	if (@valid) {
		my $done = 0;
		if (&_code_index_pdl_available()) {
			my $d = eval {
				my $mat = pdl([ map { $_->[1] } @valid ]);
				my $v = pdl([ map { [$_] } @query ]);
				[ ($mat x $v)->list ];
			};
			if (ref $d eq 'ARRAY' && @$d == @valid) { @dots = @$d; $done = 1; }
		}
		unless ($done) {
			for my $i (0 .. $#valid) {
				my $vec = $valid[$i][1];
				my $sum = 0;
				$sum += $vec->[$_] * $query[$_] for 0 .. $#query;
				$dots[$i] = $sum;
			}
		}
	}
	my %vec_rank;
	if (@valid) {
		my @vorder = sort {
			($dots[$b] // 0) <=> ($dots[$a] // 0)
				|| ($valid[$a][0]{'id'} // '') cmp ($valid[$b][0]{'id'} // '')
		} 0 .. $#valid;
		my ($last, $last_rank);
		for my $i (0 .. $#vorder) {
			my $r = $vorder[$i];
			my $id = $valid[$r][0]{'id'} // '';
			my $v = $dots[$r] // 0;
			# Cosines within 0.01 share a rank: the embedder often scores two
			# near-identical symbols a hair apart, and rank fusion must not turn
			# that noise into a full rank penalty.
			if (defined $last && abs($v - $last) <= 0.01) {
				$vec_rank{$id} = $last_rank;
			}
			else {
				$vec_rank{$id} = $i;
				$last_rank = $i;
				$last = $v;
			}
		}
	}

	# Reciprocal rank fusion (k=60) across the active signals, with balanced
	# weights (a strong exact name and rare IDF term can counter a close
	# cosine), normalised so a rank-0 row across every active signal is 1.
	my $RRF_K = 60;
	my %weight = $hybrid
		? ( vec => 0.4, lex => 0.3, bm25 => 0.3 )
		: ( vec => 0.6, lex => 0.4 );
	$weight{'lex'} = 0 unless $lex_signal;
	$weight{'bm25'} = 0 unless keys %bm_rank;
	my $max_rrf = 0;
	$max_rrf += ($weight{$_} / ($RRF_K + 1)) for grep { $weight{$_} > 0 } qw(vec lex bm25);
	$max_rrf = 1 unless $max_rrf > 0;
	my @scored;
	foreach my $i (0 .. $#valid) {
		my $row = $valid[$i][0];
		my $id = $row->{'id'} // '';
		my $rrf = 0;
		$rrf += $weight{'vec'} / ($RRF_K + 1 + $vec_rank{$id})
			if $weight{'vec'} > 0 && defined $vec_rank{$id};
		$rrf += $weight{'lex'} / ($RRF_K + 1 + $lex_rank{$id})
			if $weight{'lex'} > 0 && defined $lex_rank{$id};
		$rrf += $weight{'bm25'} / ($RRF_K + 1 + $bm_rank{$id})
			if $weight{'bm25'} > 0 && defined $bm_rank{$id};
		my $score = $max_rrf > 0 ? $rrf / $max_rrf : 0;
		# An exact symbol name in the query is a direct hit, not a similarity.
		if (length($query_text) && lc($row->{'name'} // '') eq lc($query_text)) {
			$score = $score + (1 - $score) * 0.3;
		}
		next if $score < $min_score;
		push @scored, {
			id => $row->{'id'}, path => $row->{'path'}, name => $row->{'name'},
			kind => $row->{'kind'}, start => $row->{'start'}, end => $row->{'end'},
			score => $score,
		};
	}
	@scored = sort { $b->{'score'} <=> $a->{'score'} || $a->{'id'} cmp $b->{'id'} } @scored;
	# Diversity: at most four chunks from one path (or the limit when smaller),
	# then fill to the limit. A file can hold the edit site and its neighbours.
	my $per_path_cap = @filters ? $limit : 4;
	my (@kept, %per_path);
	foreach my $row ( @scored ) {
		my $p = $row->{'path'} // '';
		next if ($per_path{$p} // 0) >= $per_path_cap;
		$per_path{$p}++;
		push @kept, $row;
		last if @kept >= $limit;
	}
	@scored = @kept;
	return &_code_index_query_finish($text, $opts, { ok => 1, model => $model, dim => scalar @query, matches => \@scored });
}

# Exact-name lookup over the chunk index, for read-by-symbol: every chunk
# whose symbol is exactly $opts->{name} (and whose path is $opts->{path} when
# given), best path order, capped at 21 so a caller can tell an overflow from
# an exact count. No embedding call and no ranking: an exact name is a lookup,
# not a search, and the semantic query's per-path diversity cap must not hide
# a same-named definition. The ranges are the index's, from the last landed
# build, so a caller that reads live files must re-validate them there (the
# read tool re-chunks the live file and drops candidates that moved).
sub code_index_get_by_name {
	my ($opts) = @_;
	$opts = {} unless ref $opts eq 'HASH';
	my $name = $opts->{'name'} // '';
	$name = "$name";
	return { ok => 0, error => 'no name' } unless length $name;
	my $path = $opts->{'path'} // &code_index_path();
	my $dbh = &_code_index_db($path, 0);
	return { ok => 0, error => 'the code index is not built' } unless $dbh;
	my ($where, @args) = ('name = ?', $name);
	if (defined $opts->{'filter_path'} && length $opts->{'filter_path'}) {
		$where .= ' and path = ?';
		push @args, $opts->{'filter_path'};
	}
	my $rows = eval {
		$dbh->selectall_arrayref(
			qq{select id, path, name, kind, start, "end" from chunk where $where order by path, start limit 21},
			{ Slice => {} }, @args);
	};
	return { ok => 0, error => 'the code index is not built' } if $@ || !defined $rows;
	return { ok => 1, matches => $rows };
}

# The top hunks for a task, as a block for the system prompt: the agent does not
# have to choose a search tool, and the code is in context from the first turn.
# Reads the range from the repo so the block is the code as it stands. Never
# dies; an empty string means no block.
sub code_index_context {
	my ($text, $opts) = @_;
	$opts = {} unless ref $opts eq 'HASH';
	return '' unless defined $text && length $text;
	return '' unless &code_index_prompt_enabled();
	my $repo = (defined $opts->{'repo'} && length $opts->{'repo'}) ? $opts->{'repo'} : &coding_repo();
	my $found = eval { &code_index_query($text, {
		limit => ($opts->{'limit'} // 4),
		min_score => (defined $opts->{'min_score'} ? $opts->{'min_score'} : 0.55),
		path => &code_index_path_for_repo($repo),
		origin => 'agent', agent => 'coding-agent:context',
	}) };
	return '' unless ref $found eq 'HASH' && $found->{'ok'};
	my $rows = $found->{'matches'};
	return '' unless ref $rows eq 'ARRAY' && @$rows;
	my $max_chars = int($opts->{'max_chars'} // 10000);
	# The block can carry the whole function now: 10,000 chars holds a large
	# builder (the companion menu's range is ~2,944) with no trim, so the token
	# cost is paid per vague first ask, not per turn. A range longer than this
	# keeps its head and a ~300-char tail so the end of the function is visible;
	# the embedding cap ($CODE_INDEX_MAX_CHARS) is unrelated and stays at 1,600.
	my @out;
	foreach my $row ( @$rows ) {
		my $path = $row->{'path'} // '';
		my $start = int($row->{'start'} // 0);
		my $end = int($row->{'end'} // 0);
		next unless length $path && $start > 0 && $end >= $start;
		my $abs = $repo . '/' . $path;
		next unless -f $abs;
		my $file = eval { File::Slurp::read_file($abs) } // '';
		my $range = &coding_read_range($file, $start, $end - $start + 1);
		next unless defined $range && length $range;
		if (length $range > $max_chars) {
			# Keep the end of the function visible: a tail of ~300 chars after
			# the marker, so the closing logic is not cut away.
			my $tail = $max_chars > 900 ? 300 : int($max_chars / 3);
			my $head = $max_chars - $tail;
			$head = 1 if $head < 1;
			$range = substr($range, 0, $head) . "\n... [trimmed] ...\n" . substr($range, -$tail);
		}
		push @out, $path . ':' . $start . '-' . $end . ' '
			. ($row->{'name'} // '') . "\n" . $range;
	}
	return '' unless @out;
	return "Likely code for this task (from the code index; this is the code as it stands):\n"
		. join("\n\n", @out) . "\n";
}

sub code_index_report {
	my ($opts) = @_;
	$opts = {} unless ref $opts eq 'HASH';
	my $path = $opts->{'path'} // &code_index_path();
	my $dbh0 = &_code_index_db($path, 0);
	return { ok => 0, path => $path, error => 'not built' } unless $dbh0;
	my ($dbh, $meta, $open_error) = &_code_index_probe_recover($dbh0, $path);
	return { ok => 0, path => $path, error => $open_error } if $open_error;
	my %m = map { $_->{'k'} => $_->{'v'} } @{ $meta || [] };
	my ($count) = $dbh->selectrow_array('select count(*) from chunk');
	if (!defined $count) {
		my $err = $dbh->errstr;
		$dbh->disconnect;
		return {
			ok => 0, path => $path,
			error => &_code_index_read_error($path, $err, &_code_index_error_kind($err)),
			dbi_error => $err,
		};
	}
	my $fts_table = &_code_index_fts_present($dbh);
	$dbh->disconnect;
	return { ok => 1, path => $path, %m, chunks => ($count + 0), fts_table => $fts_table };
}

# A pure cosine, for tests and for a caller that has unpacked vectors.
sub _code_index_cosine {
	my ($a, $b) = @_;
	return 0 unless ref $a eq 'ARRAY' && ref $b eq 'ARRAY' && @$a && @$a == @$b;
	my ($dot, $na, $nb) = (0, 0, 0);
	for my $i (0 .. $#$a) {
		$dot += $a->[$i] * $b->[$i];
		$na += $a->[$i] ** 2;
		$nb += $b->[$i] ** 2;
	}
	return 0 unless $na > 0 && $nb > 0;
	return $dot / sqrt($na * $nb);
}

# One retrieval-seam item from a code query match (jawnql slice 11, job
# 00000872): `path:start-end` for a source chunk; the store id for a job or
# message chunk. Excerpt and live readback are filled by code_index_retrieve.
sub code_index_retrieval_item {
	my ($m) = @_;
	return undef unless ref $m eq 'HASH';
	my $id = defined $m->{'id'} ? "$m->{'id'}" : '';
	my $path = defined $m->{'path'} ? "$m->{'path'}" : '';
	my $kind = defined $m->{'kind'} ? "$m->{'kind'}" : '';
	return undef unless length $id || length $path;
	my $start = 0 + ($m->{'start'} || 0);
	my $end = 0 + ($m->{'end'} || 0);
	my $pointer = length $id ? $id : $path;
	$pointer = "$path:$start-$end"
		if $kind ne 'job' && $kind ne 'message' && length $path && $start > 0;
	return {
		index => 'code', pointer => $pointer, id => $id, path => $path,
		name => ($m->{'name'} // ''), kind => $kind, start => $start, end => $end,
		excerpt => ($m->{'excerpt'} // ''), score => 0 + ($m->{'score'} || 0),
	};
}

# Read back one code pointer live: a source chunk's lines come from the live
# checkout and a missing file is dropped; a job/message chunk whose store
# record is gone is dropped.
my $code_index_live_items = sub {
	my ($items, $repo) = @_;
	$repo = '.' unless defined $repo && !ref $repo && length $repo;
	my @out;
	foreach my $item ( @{ ref $items eq 'ARRAY' ? $items : [] } ) {
		next unless ref $item eq 'HASH';
		my $kind = $item->{'kind'} // '';
		my $path = $item->{'path'} // '';
		if ($kind eq 'job' || $kind eq 'message') {
			next if length $path && $path =~ m{/} && !-f $path && !-f "$repo/$path";
		}
		elsif (length $path) {
			my $live = "$repo/$path";
			next unless -f $live;
			if ($item->{'start'} > 0 && $item->{'end'} >= $item->{'start'}) {
				my $ex = '';
				eval {
					open(my $fh, '<', $live) or die "open: $!";
					my @lines = <$fh>;
					close $fh;
					my @slice = @lines[ $item->{'start'} - 1 .. $item->{'end'} - 1 ];
					$ex = join('', grep { defined } @slice);
					1;
				};
				$ex = substr($ex, 0, 400) if length $ex > 400;
				$item->{'excerpt'} = $ex if length $ex;
			}
		}
		push @out, $item;
	}
	return \@out;
};

# The Guide/Coding retrieval seam (jawnql slice 11, job 00000872): pointers and
# live excerpts over code_index_query. A source chunk's lines are read back
# from the live checkout and a missing file is dropped; a job or message chunk
# whose store record is gone is dropped. Pass `repo` for a checkout other than
# the current directory.
sub code_index_retrieve {
	my ($text, %opts) = @_;
	my $repo = (defined $opts{'repo'} && !ref $opts{'repo'} && length $opts{'repo'}) ? $opts{'repo'} : '.';
	my $service = &subs::retrieval_service_query('code', $text, \%opts,
		\&code_index_retrieval_item);
	if ($service) {
		# Bridge hits are re-read live and filtered again, so a stale bridge
		# pointer (missing file or store record) never reaches the Guide.
		$service->{'pointers'} = &subs::retrieval_filter_items(
			$code_index_live_items->($service->{'pointers'}, $repo), \%opts);
		return $service;
	}
	my $res = &code_index_query($text, \%opts);
	unless (ref $res eq 'HASH' && $res->{'ok'}) {
		my $err = (ref $res eq 'HASH' && defined $res->{'error'}) ? "$res->{'error'}" : 'query failed';
		return { ok => 0, index => 'code', error => $err };
	}
	my @pointers;
	foreach my $m ( @{ $res->{'matches'} || [] } ) {
		my $item = &code_index_retrieval_item($m);
		push @pointers, $item if $item;
	}
	@pointers = @{ &subs::retrieval_filter_items(
		$code_index_live_items->(\@pointers, $repo), \%opts) };
	return { ok => 1, index => 'code', model => $res->{'model'}, pointers => \@pointers };
}

1;

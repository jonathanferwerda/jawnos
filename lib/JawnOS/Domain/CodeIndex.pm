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
our $CODE_INDEX_CHUNKER = 3;
our $CODE_INDEX_LIMIT = 8;
our $CODE_INDEX_WORDS_MAX = 80;

# The coding agent's surface. A full tree is a background build; the benchmark
# and the first A/B use this scope so both sides see the same corpus. It covers
# lib/, the service scripts and the shared tools because a plain-words first ask
# lands on the Manager parts and route controllers as often as on Domain, and
# scripts/ is what the ask then runs. The public/js tree stays out: it is twice
# the chunk count again for a rarer query, and where.pl already returns a JS
# declaration's body by name. The chunker reads .pm/.pl/.js only, so a template
# page or firmware sketch adds nothing even if its folder is listed.
our @CODE_INDEX_DEFAULT = qw(
	lib
	perl
	scripts
	public/js/manager/thejawn_companion.js
	public/js/manager/coding.js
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
	return sha256_hex(defined $text ? $text : '');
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

# --- privacy ----------------------------------------------------------------
# The index is consumed by agents, so the text it stores and returns goes
# through the same outbound filter as a model wire. Fixed labels (no numbered
# placeholders) keep one term identical across chunks, builds and queries, so a
# filtered query still finds a filtered chunk. Loaded lazily so a plain
# code_index_chunk_file caller works without the app boot.
my $CODE_INDEX_PRIVACY_FILE = do { my $f = __FILE__; $f =~ s{/[^/]+$}{}; "$f/PrivacyFilter.pm" };
sub _code_index_privacy_state {
	return undef unless -f $CODE_INDEX_PRIVACY_FILE;
	unless (defined &subs::privacy_filter_index_state) {
		eval { require $CODE_INDEX_PRIVACY_FILE; 1 } or return undef;
	}
	return eval { subs::privacy_filter_index_state() };
}
sub _code_index_privacy_text {
	my ($state, $text) = @_;
	return $text unless defined $text && !ref $text && length $text;
	# Fail closed: without a usable state or when the filter dies, never hand
	# the raw text back to a caller that will store or show it.
	return '[redacted]' unless ref $state eq 'HASH';
	my $out = eval { &subs::privacy_filter_apply($state, $text) };
	return defined $out ? $out : '[redacted]';
}

# --- chunking ---------------------------------------------------------------
# One primary chunk per top-level Perl sub / JS function: a header, the doc
# comment, and the body, capped - plus window chunks (name~2, ...) past the
# cap for long bodies. Pure: a path and its text in, chunk hashes out.
sub code_index_chunk_file {
	my ($path, $text, $privacy_state) = @_;
	return [] unless defined $path && defined $text && length $text;
	$privacy_state = _code_index_privacy_state() unless ref $privacy_state eq 'HASH';
	$text = _code_index_privacy_text($privacy_state, $text);
	my @lines = split /\n/, $text, -1;
	my @out;
	my %seen;
	my $i = 0;
	while ($i < @lines) {
		my $line = $lines[$i];
		my ($name, $kind);
		if ($path =~ /\.(?:pm|pl)$/ && $line =~ /^\s*sub\s+([A-Za-z_]\w*)/) {
			($name, $kind) = ($1, 'sub');
		}
		elsif ($path =~ /\.js$/ && $line =~ /^\s*(?:async\s+)?function\s+([A-Za-z_\$][\w\$]*)\s*\(/) {
			($name, $kind) = ($1, 'function');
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
		my $open = () = $line =~ /\{/g;
		my $close = () = $line =~ /\}/g;
		my $end = $i;
		if (!$open || $open != $close) {
			my $j = $i + 1;
			while ($j < @lines) {
				if ($lines[$j] =~ /^\}/) { $end = $j; last; }
				$j++;
			}
			$end = $j if $j < @lines;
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
		$i = $end + 1;
	}
	return \@out;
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
				return unless $File::Find::name =~ /\.(?:pm|pl|js)$/;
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
	my $privacy_state = _code_index_privacy_state();
	my @chunks;
	foreach my $file ( sort @files ) {
		my $rel = $file;
		$rel =~ s{^\Q$repo\E/+}{};
		my $text = eval { File::Slurp::read_file($file) } // '';
		push @chunks, @{ &code_index_chunk_file($rel, $text, $privacy_state) };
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
	my $chunks = &code_index_chunks($repo, $opts->{'paths'});
	return { ok => 0, error => 'no chunks to index' } unless ref $chunks eq 'ARRAY' && @$chunks;
	my $dbh = &_code_index_db($path, 1);
	return { ok => 0, error => 'could not open the index database' } unless $dbh;

	my %existing;
	my %by_hash;
	my $rows = $dbh->selectall_arrayref('select id, text_hash, dim, vector from chunk', { Slice => {} });
	foreach my $row ( @{ $rows || [] } ) {
		next unless defined $row->{'vector'} && length $row->{'vector'};
		$existing{ $row->{'id'} } = $row;
		$by_hash{ $row->{'text_hash'} } //= $row
			if defined $row->{'text_hash'} && length $row->{'text_hash'};
	}
	# A stored vector is only reusable for the model that made it. Without this
	# check a model swap silently kept old-model vectors; when the dimension
	# differs, code_index_query then drops every row and returns no match.
	my ($meta_model) = $dbh->selectrow_array('select v from meta where k = ?', undef, 'model');
	if (defined $meta_model && length $meta_model && $meta_model ne $model) {
		%existing = ();
		%by_hash = ();
	}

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
			$chunks->[$i]{'vector'} = $reuse->{'vector'};
			$chunks->[$i]{'dim'} = $reuse->{'dim'};
		}
		else {
			push @need, $i;
			push @texts, $chunks->[$i]{'text'};
		}
	}

	my ($old_dim) = $dbh->selectrow_array('select v from meta where k = ?', undef, 'dim');
	my $dim = int($old_dim // 0);
	if (@need) {
		my $batch = int($opts->{'batch'} // 32);
		$batch = 1 if $batch < 1;
		$batch = 256 if $batch > 256;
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
			&subs::subprocessor_keepalive();
		}
	}

	$dbh->begin_work;
	$dbh->do('delete from chunk');
	my $ins = $dbh->prepare('insert or replace into chunk (id, path, name, kind, start, "end", words, text_hash, dim, vector) values (?,?,?,?,?,?,?,?,?,?)');
	my $n = 0;
	my @written;
	foreach my $c ( @$chunks ) {
		my $vec = $c->{'vector'};
		next unless defined $vec && length $vec;
		$ins->execute($c->{'id'}, $c->{'path'}, $c->{'name'}, $c->{'kind'}, $c->{'start'}, $c->{'end'}, $c->{'words'}, $c->{'hash'}, $c->{'dim'} // 0, $vec);
		push @written, $c;
		$n++;
	}
	$ins->finish;
	# The FTS5 mirror, cleared and repopulated from the rows just written. An
	# engine without FTS5 (no table, or the mirror missing for any reason) skips
	# it and records fts=0; the build never fails for the mirror.
	my $fts = 0;
	if (defined $dbh->do('delete from chunk_fts')) {
		my $fins = $dbh->prepare('insert into chunk_fts (id, path, name, words) values (?,?,?,?)');
		if ($fins) {
			$fts = 1;
			foreach my $c ( @written ) {
				unless ($fins->execute($c->{'id'}, $c->{'path'}, $c->{'name'}, $c->{'words'} // '')) {
					$fts = 0;
					last;
				}
			}
			$fins->finish;
		}
	}
	my %meta = (
		model => $model, count => $n, dim => $dim, repo => $repo,
		indexed_commit => $commit, built_at => &rightNow(), fts => $fts,
		chunker => $CODE_INDEX_CHUNKER,
	);
	foreach my $k ( sort keys %meta ) {
		$dbh->do('insert or replace into meta (k,v) values (?,?)', undef, $k, $meta{$k});
	}
	$dbh->commit;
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
	# A schema upgrade: rows were built before the FTS5 mirror existed, so the
	# next tick can populate it from the reused vectors (embedded=0). A build on
	# an engine without FTS5 records fts=0, so its absent mirror is expected and
	# never retriggers a rebuild.
	return 1 if ($report->{'chunks'} // 0) > 0
		&& !$report->{'fts_table'}
		&& !(defined $report->{'fts'} && $report->{'fts'} eq '0');
	my $commit = (defined $opts->{'commit'} && length $opts->{'commit'})
		? $opts->{'commit'} : &code_index_tracked_commit($repo);
	return (($report->{'indexed_commit'} // '') ne $commit) ? 1 : 0;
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
	my $built = eval { &code_index_build(\%build) };
	$done->();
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
	my ($terms, $words, $path, $name) = @_;
	return 0 unless ref $terms eq 'ARRAY' && @$terms;
	my $w = defined $words ? "$words" : '';
	$w = join(' ', &_code_index_words($w)) if $w =~ /[^a-z0-9 ]/;
	my $pn = join(' ', &_code_index_words(join(' ',
		map { defined $_ ? "$_" : '' } ($path, $name))));
	my $hay = ' ' . $w . ' ' . $pn . ' ';
	my $hit = 0;
	foreach my $term ( @$terms ) {
		next unless defined $term && !ref $term && length $term;
		$hit++ if index($hay, " $term ") >= 0;
	}
	return $hit / scalar @$terms;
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
		my $dbh = DBI->connect("dbi:SQLite:dbname=$db", '', '', {
			RaiseError => 0, PrintError => 0, AutoCommit => 1,
			sqlite_busy_timeout => 2000,
		}) or die "connect\n";
		my @chain = &_code_index_proc_chain();
		my ($origin, $agent) = &_code_index_caller($opts);
		my $now    = time() * 1000;
		my $minute = POSIX::strftime('%Y-%m-%d %H:%M', localtime);
		my $uuid   = sprintf('%d-%d-%d', time, $$, int(rand(1_000_000)));
		my $privacy_state = &_code_index_privacy_state();
		my $query = &_code_index_privacy_text($privacy_state, &_code_index_text_utf8($text));
		$query =~ s/[\x00-\x1f]+/ /g;
		$query = substr($query, 0, 400);
		my $matches = (ref $result eq 'HASH' && $result->{'ok'} && ref $result->{'matches'} eq 'ARRAY')
			? scalar @{ $result->{'matches'} } : 0;
		my $model = (ref $result eq 'HASH' && defined $result->{'model'})
			? substr(&_code_index_text_utf8($result->{'model'}), 0, 100) : '';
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
		$dbh->disconnect;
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

sub code_index_query {
	my ($text, $opts) = @_;
	$opts = {} unless ref $opts eq 'HASH';
	$text = '' unless defined $text;
	$text =~ s/^\s+|\s+$//g;
	return { ok => 0, error => 'no query' } unless length $text;
	my $path = $opts->{'path'} // &code_index_path();
	my $dbh = &_code_index_db($path, 0);
	return &_code_index_query_finish($text, $opts, { ok => 0, error => 'the code index is not built' }) unless $dbh;
	my $meta = $dbh->selectall_arrayref('select k, v from meta', { Slice => {} }) || [];
	my %m = map { $_->{'k'} => $_->{'v'} } @{$meta};
	my $model = $m{'model'} // &code_index_model();
	my $limit = int($opts->{'limit'} // $CODE_INDEX_LIMIT);
	$limit = 1 if $limit < 1;
	$limit = 20 if $limit > 20;
	my $min_score = defined $opts->{'min_score'} ? $opts->{'min_score'} + 0 : 0;
	# A DB built before the words column has none; query it without rather than
	# fail. The next build adds and fills it.
	my $cols = $dbh->selectall_arrayref('pragma table_info(chunk)', { Slice => {} }) || [];
	my $has_words = grep { ($_->{'name'} // '') eq 'words' } @$cols;
	my $sql = 'select id, path, name, kind, start, "end"' . ($has_words ? ', words' : '')
		. ', dim, vector from chunk';
	my $rows = $dbh->selectall_arrayref($sql, { Slice => {} }) || [];
	my @filters;
	if (ref $opts->{'paths'} eq 'ARRAY') {
		foreach my $fp ( @{ $opts->{'paths'} } ) {
			my $f = &_code_index_filter_path($fp);
			push @filters, $f if length $f;
		}
	}
	if (@filters) {
		$rows = [ grep {
			my $rp = $_->{'path'} // '';
			grep { $rp eq $_ || index($rp, "$_/") == 0 } @filters;
		} @$rows ];
		unless (@$rows) {
			$dbh->disconnect;
			return &_code_index_query_finish($text, $opts, { ok => 1, model => $model, matches => [] });
		}
	}
	# Embed the substantive prose, not the whole task: a sentence that says
	# "add a test" or "do not commit" is not a description of the code.
	my $privacy_state = _code_index_privacy_state();
	my $query_text = _code_index_privacy_text($privacy_state, &_code_index_query_text($text));
	my @terms = &_code_index_query_terms($query_text);
	# BM25 candidates from the FTS5 mirror, when it exists. The raw score is
	# -bm25 (higher is better); it is normalised to 0..1 below. A missing table
	# or an empty match keeps the cosine+lexical fallback.
	my %bm25;
	my $fts_match = '';
	if (&_code_index_fts_present($dbh)) {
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
	$dbh->disconnect;
	return &_code_index_query_finish($text, $opts, { ok => 0, error => 'the code index is empty' }) unless @$rows;
	my $emb = &_semantic_embed([$query_text], $model, { batch => 1, request_timeout => 30, connect_timeout => 8 });
	return &_code_index_query_finish($text, $opts, { ok => 0, error => ($emb->{'error'} // 'the embedding call failed'), model => $model })
		unless ref $emb eq 'HASH' && $emb->{'ok'};
	my @query = map { 0 + $_ } @{ $emb->{'embeddings'}[0] || [] };
	return &_code_index_query_finish($text, $opts, { ok => 0, error => 'the query embedding is empty', model => $model }) unless @query;
	&_semantic_normalize(\@query);
	# Normalise the BM25 candidates to 0..1. With no spread (one candidate, or
	# ties) the best scores 1; a row outside the mirror scores 0.
	my ($bm_min, $bm_max);
	if (%bm25) {
		$bm_min = $bm_max = (values %bm25)[0];
		foreach my $v ( values %bm25 ) {
			$bm_min = $v if $v < $bm_min;
			$bm_max = $v if $v > $bm_max;
		}
	}
	my $hybrid = length $fts_match ? 1 : 0;
	my @scored;
	foreach my $row ( @$rows ) {
		my @vec = unpack('f*', $row->{'vector'} // '');
		next unless @vec && @vec == @query;
		my $dot = 0;
		$dot += $vec[$_] * $query[$_] for 0 .. $#query;
		my $lex = &_code_index_lexical_score(\@terms, $row->{'words'}, $row->{'path'}, $row->{'name'});
		my $score;
		if ($hybrid) {
			my $fts_norm = 0;
			if (defined $bm_max && exists $bm25{ $row->{'id'} }) {
				$fts_norm = ($bm_max > $bm_min)
					? ($bm25{ $row->{'id'} } - $bm_min) / ($bm_max - $bm_min)
					: 1;
			}
			$score = 0.6 * $dot + 0.2 * $lex + 0.2 * $fts_norm;
		}
		else {
			$score = 0.75 * $dot + 0.25 * $lex;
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
	# Filter the returned symbols once, not every row of the corpus: the index's
	# text was filtered at build time, and the filter's regex chain over 20k
	# rows cost about 4s per query. A term added since the build is still
	# filtered on the way out.
	foreach my $row ( @scored ) {
		$row->{'name'} = _code_index_privacy_text($privacy_state, $row->{'name'} // '');
	}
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
	my $privacy_state = _code_index_privacy_state();
	$name = _code_index_privacy_text($privacy_state, $name);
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
	for my $row ( @$rows ) {
		$row->{'name'} = _code_index_privacy_text($privacy_state, $row->{'name'} // '');
	}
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
		my $privacy_state = _code_index_privacy_state();
		$range = _code_index_privacy_text($privacy_state, $range);
		if (length $range > $max_chars) {
			# Keep the end of the function visible: a tail of ~300 chars after
			# the marker, so the closing logic is not cut away.
			my $tail = $max_chars > 900 ? 300 : int($max_chars / 3);
			my $head = $max_chars - $tail;
			$head = 1 if $head < 1;
			$range = substr($range, 0, $head) . "\n... [trimmed] ...\n" . substr($range, -$tail);
		}
		push @out, $path . ':' . $start . '-' . $end . ' '
			. _code_index_privacy_text($privacy_state, $row->{'name'} // '') . "\n" . $range;
	}
	return '' unless @out;
	return "Likely code for this task (from the code index; this is the code as it stands):\n"
		. join("\n\n", @out) . "\n";
}

sub code_index_report {
	my ($opts) = @_;
	$opts = {} unless ref $opts eq 'HASH';
	my $path = $opts->{'path'} // &code_index_path();
	my $dbh = &_code_index_db($path, 0);
	return { ok => 0, path => $path, error => 'not built' } unless $dbh;
	my $meta = $dbh->selectall_arrayref('select k, v from meta', { Slice => {} }) || [];
	my %m = map { $_->{'k'} => $_->{'v'} } @{$meta};
	my ($count) = $dbh->selectrow_array('select count(*) from chunk');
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

1;

package subs;

# MemoryIndex - a machine-local embedding index over the person's own records.
#
# This is the third index, after Semantic.pm (help topics) and CodeIndex.pm
# (source code). It covers the text a person actually wrote or received:
# Notes rows and the notes on appointments. The index stores a pointer and a
# short excerpt, never a second full copy of the record. A query fetches the
# live row through the same visibility rules the rest of the house uses, so a
# hidden or deleted record cannot be named by a stale vector.
#
# The index is derived and machine-local: run/memory_index.db (SQLite, WAL
# off, gitignored). It never syncs. A model change rebuilds it; an unchanged
# chunk keeps its vector. Private apps are never indexed: a plaintext index is
# not a private place. Sealed notes are skipped because their text is
# ciphertext, not a note the person filed.
#
# The default embedder is granite-embedding:278m, the model the house embed
# hub already serves for the code index. It tied all-minilm on the synthetic
# record fixture, and keeping one model warm is cheaper than loading a second.
# A local CPU can set memory_index_model to all-minilm for a faster build.
#
# Loaded on demand by lib/JawnOS/Domain/Loader.pm.

use strict;
use warnings;
use utf8;

use Digest::SHA qw(sha256_hex);
use File::Basename qw(dirname);
use Fcntl qw(:flock);
use Time::HiRes qw(time);
use Mojo::JSON qw(encode_json decode_json);

our $MEMORY_INDEX_MODEL       = 'granite-embedding:278m';
# Version 4 adds title_words (a title boost in the lexical half); an older
# index upgrades in place on its next build (vectors are reused by text_hash).
our $MEMORY_INDEX_VERSION     = 4;
our $MEMORY_INDEX_MAX_CHARS   = 1200;
our $MEMORY_INDEX_OVERLAP     = 120;
# A chunk is one bounded part plus its header, so it can never hold more than
# about 500 unique words. The index cap sits above that and drops nothing; a
# long, dense note keeps its last line in the lexical half and the FTS mirror.
# A query is a question, not a document, so it keeps the old 80-word ceiling:
# one long question must not turn the FTS OR into a wide scan.
our $MEMORY_INDEX_WORDS_MAX   = 512;
our $MEMORY_INDEX_QUERY_WORDS = 80;
our $MEMORY_INDEX_LIMIT       = 8;
our $MEMORY_INDEX_SOURCE_CAP  = 5000;
our $MEMORY_INDEX_EXCERPT     = 300;

# Query-time caches and the optional PDL matrix product. The schema flags are
# cached by the db file's shape, query embeddings by model and text, and a
# large row set is narrowed to its lexical and BM25 leaders before vectors are
# unpacked.
our %MEMORY_INDEX_SCHEMA_CACHE;
our %MEMORY_INDEX_EMBED_CACHE;
my @MEMORY_INDEX_EMBED_CACHE_ORDER;
our $MEMORY_INDEX_EMBED_CACHE_MAX = 128;
our $MEMORY_INDEX_EMBED_CACHE_TTL = 600;
our $MEMORY_INDEX_CANDIDATE_CAP  = 512;
my $MEMORY_INDEX_PDL;
my $MEMORY_INDEX_PDL_CHECKED = 0;

# Words that carry no record. Kept local because this index is a reader, not
# another writer to the Guide's vocabulary.
my %MEMORY_STOP = map { $_ => 1 } qw(
	a an and are as at be been but by can could did do does for from had has
	have he her him his how i if in into is it its me my no not of on or our
	she should so than that the their them then there these they this those
	to too us was we were what when where which who why will with would you
	your please tell show give get want need like help about over under just
	now something anything stuff thing things much many
);

# The path. JAWNOS_MEMORY_INDEX points a test or a one-off run at another
# file; otherwise it lives beside the house's other runtime files.
sub memory_index_path {
	my ($path) = @_;
	return $path if defined $path && length $path;
	return $ENV{'JAWNOS_MEMORY_INDEX'}
		if defined $ENV{'JAWNOS_MEMORY_INDEX'} && length $ENV{'JAWNOS_MEMORY_INDEX'};
	my $dir = eval { &runtime_dir() } || '.';
	return $dir . '/memory_index.db';
}

# Whether this machine builds the index on its own. A server or computer does;
# a phone, tablet or controller asks the house rather than embedding every note
# on its own battery. `mail/memory_index_enabled` forces it either way.
sub memory_index_enabled {
	my $v = eval { &setting_grabber({ app => 'mail', setting => 'memory_index_enabled' }) };
	if (defined $v && !ref $v && length $v) {
		$v =~ s/^\s+|\s+$//g;
		return 0 if $v =~ /^(?:off|0|no|false|disabled)$/i;
		return 1 if $v =~ /^(?:on|1|yes|true|enabled)$/i;
	}
	my $device = eval { &device_setter() } || '';
	return 1 if $device eq 'server' || $device eq 'computer';
	return 0;
}

# The embedder this house uses for record memory. The code index has its own
# setting; keeping them separate lets the two corpora move at their own pace.
sub memory_index_model {
	my $m = eval { &setting_grabber({ app => 'mail', setting => 'memory_index_model' }) };
	$m = '' unless defined $m && !ref $m;
	$m =~ s/^\s+|\s+$//g;
	return $m if length $m;
	return $MEMORY_INDEX_MODEL;
}

sub memory_index_text_hash {
	my ($text) = @_;
	return sha256_hex(defined $text ? $text : '');
}

sub _memory_index_pack_vector {
	my ($array) = @_;
	return undef unless ref $array eq 'ARRAY';
	require MIME::Base64;
	return MIME::Base64::encode_base64(pack('f*', map { 0 + $_ } @{$array}), '');
}

sub _memory_index_unpack_vector {
	my ($b64) = @_;
	return undef unless defined $b64 && !ref $b64 && length $b64;
	require MIME::Base64;
	my $bytes = eval { MIME::Base64::decode_base64($b64) };
	return undef unless defined $bytes && length $bytes;
	my @v = unpack('f*', $bytes);
	return \@v;
}

# Raw index rows use pack('f*') BLOBs; the JQV1 envelope carries the landed
# QuantizedVector min/step/int8-code layout for the future native writer.
# A bad envelope yields no vector so lexical/BM25 scoring still runs.
our $MEMORY_INDEX_DECODE_VECTOR_BLOB = sub {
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

# Partial vectors from a killed model build live in a sidecar beside the index;
# a resumed build reuses them and the live index keeps its previous rows until
# the whole build succeeds.
sub _memory_index_partial_path {
	my ($path) = @_;
	return $path . '.partial.json';
}

sub _memory_index_partial_read {
	my ($path, $backend, $model) = @_;
	my $file = &_memory_index_partial_path($path);
	return {} unless -f $file;
	my $raw = eval { local $/; open my $fh, '<', $file or die $!; <$fh> };
	my $data = defined $raw ? eval { decode_json($raw) } : undef;
	return {} unless ref $data eq 'HASH';
	return {} unless ($data->{'version'} // 0) == $MEMORY_INDEX_VERSION
		&& ($data->{'backend'} // '') eq $backend
		&& ($data->{'model'} // '') eq $model;
	return ref $data->{'docs'} eq 'HASH' ? $data->{'docs'} : {};
}

sub _memory_index_partial_write {
	my ($path, $backend, $model, $docs) = @_;
	my $file = &_memory_index_partial_path($path);
	my $json = encode_json({
		version => $MEMORY_INDEX_VERSION, backend => $backend, model => $model,
		updated => int(time()), docs => $docs,
	});
	my $tmp = $file . '.tmp.' . $$;
	open(my $fh, '>:raw', $tmp) or return 0;
	print {$fh} $json or do { close $fh; unlink $tmp; return 0 };
	close($fh) or do { unlink $tmp; return 0 };
	unless (rename($tmp, $file)) { unlink $tmp; return 0; }
	return 1;
}

# The index is machine-local, so its chunks, queries and returned excerpts stay
# raw: the outbound privacy filter belongs to the embedding wire
# (ai_embedding_texts), which filters document and query text when the endpoint
# is remote.

# A note is readable when it is the person's own plain text. The stored form
# of a sealed note is a base64 container with no whitespace and a `:::---:::`
# marker; a long base64 run is the same signal. This is deliberately the same
# test records_mailbox_body_readable uses, so the two readers agree.
sub memory_index_readable {
	my ($text) = @_;
	return 0 unless defined $text && !ref $text;
	return 0 unless length $text;
	return 0 if index($text, ':::---:::') >= 0;
	my $s = $text;
	$s =~ s/[[:cntrl:]]//g;
	return 0 unless $s =~ /\S/;
	return 0 if length($text) >= 60 && $text !~ /\s/ && $text =~ m{^[A-Za-z0-9+/=:_-]+$};
	return 1;
}

# A small stem so "decisions" and "decision" meet in the lexical half. The
# help index has its own stemmer; this one only has to be consistent within
# this corpus and its queries.
sub memory_index_stem {
	my ($word) = @_;
	$word = lc($word // '');
	return '' unless length $word;
	$word =~ s/ies$/y/;
	$word =~ s/(?:es|s)$// if length($word) > 3;
	$word =~ s/(?:ing|ed)$// if length($word) > 4;
	return $word;
}

sub memory_index_words {
	my ($text, $max) = @_;
	$max = $MEMORY_INDEX_WORDS_MAX unless defined $max && $max > 0;
	my %seen;
	my @out;
	my $s = lc(defined $text ? "$text" : '');
	$s =~ s/[^a-z0-9]+/ /g;
	foreach my $raw ( split /\s+/, $s ) {
		next unless length($raw) > 1;
		next if $MEMORY_STOP{$raw};
		my $w = &memory_index_stem($raw);
		next unless length $w;
		next if $seen{$w}++;
		push @out, $w;
		last if @out >= $max;
	}
	return join(' ', @out);
}

# A local date for a record. The house's zone is the person's calendar; a
# missing zone falls back to the box's own localtime.
sub memory_index_when {
	my ($ts, $zone) = @_;
	return '' unless defined $ts && "$ts" =~ /^\d+$/;
	$zone = eval { &clock_zone_house() } || 'UTC' unless defined $zone && length $zone;
	my $text = eval { &clock_zone_text(0 + $ts, $zone, '%A %B %d, %Y') };
	return $text if defined $text && length $text;
	my @t = localtime(int($ts) / 1000);
	return sprintf('%04d-%02d-%02d', $t[5] + 1900, $t[4] + 1, $t[3]);
}

# Split one record's text into bounded, overlapping chunks. A paragraph is
# kept whole when it fits; a long paragraph is cut on sentence boundaries and
# only then on characters, so a chunk is usually a thought rather than half a
# word.
sub memory_index_split_text {
	my ($text) = @_;
	$text = '' unless defined $text;
	$text =~ s/\r\n?/\n/g;
	$text =~ s/[ \t]+/ /g;
	my @units;
	foreach my $para ( split /\n\s*\n/, $text ) {
		$para =~ s/^\s+|\s+$//g;
		next unless length $para;
		$para =~ s/\s+/ /g;
		if (length($para) <= $MEMORY_INDEX_MAX_CHARS) {
			push @units, $para;
			next;
		}
		my @sentences;
		foreach my $sentence ( split /(?<=[.!?])\s+/, $para ) {
			$sentence =~ s/^\s+|\s+$//g;
			next unless length $sentence;
			if (length($sentence) <= $MEMORY_INDEX_MAX_CHARS) {
				push @sentences, $sentence;
				next;
			}
			my $rest = $sentence;
			while (length($rest) > $MEMORY_INDEX_MAX_CHARS) {
				push @sentences, substr($rest, 0, $MEMORY_INDEX_MAX_CHARS);
				$rest = substr($rest, $MEMORY_INDEX_MAX_CHARS);
			}
			push @sentences, $rest if length $rest;
		}
		push @units, @sentences;
	}
	my @out;
	my $buf = '';
	foreach my $unit ( @units ) {
		my $add = length($buf) ? ' ' . $unit : $unit;
		if (length($buf) && length($buf) + length($add) > $MEMORY_INDEX_MAX_CHARS) {
			push @out, $buf;
			my $tail = length($buf) > $MEMORY_INDEX_OVERLAP
				? substr($buf, -$MEMORY_INDEX_OVERLAP)
				: $buf;
			$tail =~ s/^\S*\s+// if length($tail) > 1;
			$buf = length($tail) ? $tail . ' ' . $unit : $unit;
		}
		else {
			$buf .= $add;
		}
	}
	push @out, $buf if length $buf;
	return \@out;
}

sub memory_index_excerpt {
	my ($text) = @_;
	$text = '' unless defined $text;
	$text =~ s/\s+/ /g;
	$text =~ s/^\s+|\s+$//g;
	return $text if length($text) <= $MEMORY_INDEX_EXCERPT;
	return substr($text, 0, $MEMORY_INDEX_EXCERPT) . '...';
}

sub memory_index_title {
	my ($text, $fallback) = @_;
	$fallback = '' unless defined $fallback;
	foreach my $line ( split /\r?\n/, defined $text ? "$text" : '' ) {
		$line =~ s/\s+/ /g;
		$line =~ s/^\s+|\s+$//g;
		next unless length $line;
		return substr($line, 0, 80) if length($line) > 3;
	}
	return substr($fallback, 0, 80);
}

# The documents this index covers. An explicit `documents` list is the test
# and benchmark seam; otherwise the live Notes and appointment notes are read
# newest first, bounded. Private apps are excluded before the text is touched.
sub memory_index_chunks {
	my ($opts) = @_;
	$opts = {} unless ref $opts eq 'HASH';
	my $cap = int($opts->{'limit'} // $MEMORY_INDEX_SOURCE_CAP);
	$cap = 1 if $cap < 1;
	$cap = $MEMORY_INDEX_SOURCE_CAP if $cap > $MEMORY_INDEX_SOURCE_CAP;

	my @docs;
	if (ref $opts->{'documents'} eq 'ARRAY') {
		foreach my $d ( @{ $opts->{'documents'} } ) {
			next unless ref $d eq 'HASH';
			my $app = $d->{'app'} // '';
			next if length $app && (&app_private_now($app) || &app_hidden_now($app));
			my $text = $d->{'text'} // '';
			next unless &memory_index_readable($text);
			push @docs, {
				source => ($d->{'source'} // 'note'),
				uuid   => ($d->{'uuid'} // ''),
				app    => ($d->{'app'} // ''),
				ts     => ($d->{'ts'} // $d->{'timestamp'} // 0),
				title  => ($d->{'title'} // ''),
				text   => $text,
			};
		}
	}
	else {
		my $deleted = eval { &notes_delete_marker() } || 'deleting';
		my $notes = eval {
			&db_query(
				"select uuid, app, timestamp, text from notes"
				. " where coalesce(text, '') != '' and coalesce(ost, '') != ?"
				. " and uuid not like 'appdraft%'"
				. " order by cast(timestamp as integer) desc limit ?",
				$deleted, $cap)->hashes;
		} || [];
		foreach my $row ( @{$notes} ) {
			my $app = $row->{'app'} // '';
			next if length $app && &app_private_now($app);
			next if length $app && &app_hidden_now($app);
			my $text = $row->{'text'} // '';
			next unless &memory_index_readable($text);
			push @docs, {
				source => 'note',
				uuid   => ($row->{'uuid'} // ''),
				app    => $app,
				ts     => ($row->{'timestamp'} // 0),
				title  => &memory_index_title($text, $app || 'note'),
				text   => $text,
			};
		}
		my $appts = eval {
			&db_query(
				"select * from appointments"
				. " where (coalesce(notes, '') != '' or coalesce(start_notes, '') != '' or coalesce(end_notes, '') != '')"
				. " and coalesce(ost, '') != ?"
				. " order by cast(timestamp as integer) desc limit ?",
				$deleted, $cap)->hashes;
		} || [];
		foreach my $row ( @{$appts} ) {
			my $app = $row->{'app'} // '';
			next if length $app && &app_private_now($app);
			next if length $app && &app_hidden_now($app);
			# A public app's row can still be private through a construct
			# (account, project, club and the other social fields). The same
			# rank the reader uses is the gate here.
			next if &appointment_private_now($row);
			my $text = join(' ', grep { defined && length } (
				$row->{'notes'}, $row->{'start_notes'}, $row->{'end_notes'}
			));
			$text =~ s/\s+/ /g;
			$text =~ s/^\s+|\s+$//g;
			next unless &memory_index_readable($text);
			push @docs, {
				source => 'appointment',
				uuid   => ($row->{'uuid'} // ''),
				app    => $app,
				ts     => ($row->{'timestamp'} // 0),
				title  => &memory_index_title($text, ($row->{'type'} // '') || $app || 'appointment'),
				text   => $text,
				type   => ($row->{'type'} // ''),
			};
		}
	}

	my @chunks;
	my $zone = eval { &clock_zone_house() } || 'UTC';
	foreach my $doc ( @docs ) {
		next unless length($doc->{'uuid'} // '');
		my $header = $doc->{'source'} eq 'appointment'
			? 'Appointment ' . ($doc->{'app'} || 'record')
				. (length($doc->{'type'} // '') ? ' (' . $doc->{'type'} . ')' : '')
				. ' on ' . (&memory_index_when($doc->{'ts'}, $zone) || 'an unknown date') . ': '
			: 'Note' . (length($doc->{'app'} // '') ? ' (' . $doc->{'app'} . ')' : '')
				. ' on ' . (&memory_index_when($doc->{'ts'}, $zone) || 'an unknown date') . ': ';
		my $doc_title = $doc->{'title'} // '';
		my $doc_text = $doc->{'text'} // '';
		my $parts = &memory_index_split_text($doc_text);
		my $seq = 0;
		foreach my $part ( @{$parts} ) {
			next unless defined $part && length $part;
			my $text = $header . $part;
			next unless length $text >= 8;
			push @chunks, {
				id       => $doc->{'source'} . ':' . $doc->{'uuid'} . ':' . $seq,
				source   => $doc->{'source'},
				uuid     => $doc->{'uuid'},
				app      => $doc->{'app'},
				ts       => 0 + $doc->{'ts'},
				seq      => $seq,
				title    => $doc_title,
				title_words => &memory_index_words($doc_title),
				text     => $text,
				excerpt  => &memory_index_excerpt($part),
				words    => &memory_index_words($text . ' ' . $doc_title),
				hash     => &memory_index_text_hash($text),
			};
			$seq++;
		}
	}
	return \@chunks;
}

sub _memory_index_db {
	my ($path, $create) = @_;
	require DBI;
	my $dbh = DBI->connect("dbi:SQLite:dbname=$path", '', '', {
		RaiseError => 0, PrintError => 0, ReadOnly => ($create ? 0 : 1),
	});
	return undef unless $dbh;
	if ($create) {
		$dbh->do('create table if not exists chunk (id text primary key, source text, uuid text, app text, ts int, seq int, title text, title_words text, excerpt text, words text, text_hash text, dim int, vector blob)');
		$dbh->do('create table if not exists meta (k text primary key, v text)');
		my $cols = $dbh->selectall_arrayref('pragma table_info(chunk)', { Slice => {} }) || [];
		unless (grep { ($_->{'name'} // '') eq 'title_words' } @$cols) {
			$dbh->do('alter table chunk add column title_words text');
		}
		$dbh->do('create index if not exists idx_memory_chunk_uuid on chunk(uuid)');
		$dbh->do('create index if not exists idx_memory_chunk_source on chunk(source, uuid)');
		$dbh->do('create index if not exists idx_memory_chunk_ts on chunk(ts)');
		# The FTS5 mirror is optional. An engine without FTS5 still builds the
		# vector index; the query keeps its IDF cosine + lexical score.
		eval {
			$dbh->do("create virtual table if not exists chunk_fts using fts5(id, source, app, title, words, tokenize='unicode61')");
			1;
		};
	}
	return $dbh;
}

sub _memory_index_pdl_available {
	return $MEMORY_INDEX_PDL ? 1 : 0 if $MEMORY_INDEX_PDL_CHECKED;
	$MEMORY_INDEX_PDL_CHECKED = 1;
	$MEMORY_INDEX_PDL = eval { require PDL; PDL->import; 1 } ? 1 : 0;
	return $MEMORY_INDEX_PDL ? 1 : 0;
}

sub _memory_index_schema {
	my ($dbh, $path) = @_;
	my @st = stat($path);
	my @wst = stat("$path-wal");
	my $key = join(':', $path, $st[9] // 0, $st[7] // 0, $wst[9] // 0, $wst[7] // 0);
	my $hit = $MEMORY_INDEX_SCHEMA_CACHE{$key};
	return $hit if ref $hit eq 'HASH';
	my $cols = $dbh->selectall_arrayref('pragma table_info(chunk)', { Slice => {} }) || [];
	my $has_title = grep { ($_->{'name'} // '') eq 'title_words' } @$cols;
	my $schema = {
		has_title_words => ($has_title ? 1 : 0),
		fts => &_memory_index_fts_present($dbh),
	};
	%MEMORY_INDEX_SCHEMA_CACHE = () if keys %MEMORY_INDEX_SCHEMA_CACHE >= 8;
	$MEMORY_INDEX_SCHEMA_CACHE{$key} = $schema;
	return $schema;
}

sub _memory_index_embed_cached {
	my ($texts, $model, $opts) = @_;
	$texts = [] unless ref $texts eq 'ARRAY';
	return &_semantic_embed($texts, $model, $opts) unless @{$texts};
	my $m = (defined $model && length $model) ? $model : &memory_index_model();
	my ($now, $ttl) = (time(), $MEMORY_INDEX_EMBED_CACHE_TTL);
	my (@out, @miss_idx, @miss_texts, @miss_key);
	for my $i (0 .. $#{$texts}) {
		my $raw = defined $texts->[$i] ? "$texts->[$i]" : '';
		my $key = $m . "\x1f" . sha256_hex($raw);
		my $hit = $MEMORY_INDEX_EMBED_CACHE{$key};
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
			$MEMORY_INDEX_EMBED_CACHE{ $miss_key[$j] } = { at => $now, vector => [ map { 0 + $_ } @{$vec} ] };
			push @MEMORY_INDEX_EMBED_CACHE_ORDER, $miss_key[$j];
			while (@MEMORY_INDEX_EMBED_CACHE_ORDER > $MEMORY_INDEX_EMBED_CACHE_MAX) {
				my $old = shift @MEMORY_INDEX_EMBED_CACHE_ORDER;
				delete $MEMORY_INDEX_EMBED_CACHE{$old} if defined $old;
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

sub _memory_index_fts_present {
	my ($dbh) = @_;
	return 0 unless $dbh;
	my $row = $dbh->selectrow_array(
		"select 1 from sqlite_master where type = 'table' and name = 'chunk_fts'");
	return $row ? 1 : 0;
}

sub _memory_index_fts_match {
	my ($terms) = @_;
	return '' unless ref $terms eq 'ARRAY' && @{$terms};
	my %seen;
	my @quoted;
	foreach my $term ( @{$terms} ) {
		next unless defined $term && !ref $term;
		next unless $term =~ /^[A-Za-z0-9_]+$/;
		next if length($term) < 2;
		next if $seen{$term}++;
		push @quoted, '"' . $term . '"';
	}
	return join(' OR ', @quoted);
}

sub memory_index_source_watermark {
	my ($opts) = @_;
	$opts = {} unless ref $opts eq 'HASH';
	return $opts->{'source_watermark'} if defined $opts->{'source_watermark'};
	my $n = eval { &db_query('select max(cast(server_time as integer)) as t from notes')->hash } || {};
	my $a = eval { &db_query('select max(cast(server_time as integer)) as t from appointments')->hash } || {};
	my $x = 0 + ($n->{'t'} // 0);
	my $y = 0 + ($a->{'t'} // 0);
	return $x > $y ? $x : $y;
}

# Build or refresh the index. An unchanged chunk (same id and text hash) keeps
# its vector; only the delta reaches the embedder. A model or backend change
# drops the old vectors. A failed embed leaves the previous index in place.
sub memory_index_build {
	my ($opts) = @_;
	$opts = {} unless ref $opts eq 'HASH';
	my $path = $opts->{'path'} // &memory_index_path();
	my $backend = lc($opts->{'backend'} // 'ollama');
	$backend = 'ollama' unless length $backend;
	my $model = $opts->{'model'} // &memory_index_model();
	my $started = time;
	my $chunks = &memory_index_chunks($opts);
	return { ok => 0, error => 'no records to index', path => $path }
		unless ref $chunks eq 'ARRAY' && @{$chunks};

	my $dbh = &_memory_index_db($path, 1);
	return { ok => 0, error => 'could not open the memory index', path => $path }
		unless $dbh;

	my %existing;
	my $rows = $dbh->selectall_arrayref(
		'select id, source, uuid, app, ts, seq, title, title_words, excerpt, words, text_hash, dim, vector from chunk',
		{ Slice => {} }) || [];
	foreach my $row ( @{$rows} ) {
		$existing{ $row->{'id'} } = $row;
	}
	my ($meta_model) = $dbh->selectrow_array('select v from meta where k = ?', undef, 'model');
	my ($meta_backend) = $dbh->selectrow_array('select v from meta where k = ?', undef, 'backend');
	if ((defined $meta_model && length $meta_model && $meta_model ne $model)
		|| (defined $meta_backend && length $meta_backend && $meta_backend ne $backend)) {
		%existing = ();
	}
	my %partial = $backend eq 'lexical' ? ()
		: %{ &_memory_index_partial_read($path, $backend, $model) };

	my (@need, @texts);
	my $dim = 0;
	for my $i ( 0 .. $#$chunks ) {
		my $c = $chunks->[$i];
		my $old = $existing{ $c->{'id'} };
		if ($backend eq 'lexical') {
			$c->{'dim'} = 0;
			$c->{'vector'} = '';
			next;
		}
		if ($old && defined $old->{'vector'} && length $old->{'vector'}
			&& ($old->{'text_hash'} // '') eq $c->{'hash'}) {
			$c->{'vector'} = $old->{'vector'};
			$c->{'dim'} = $old->{'dim'};
			$dim ||= ($old->{'dim'} // 0);
		}
		elsif (ref $partial{ $c->{'id'} } eq 'HASH'
			&& ($partial{ $c->{'id'} }{'text_hash'} // '') eq $c->{'hash'}) {
			my $vec = &_memory_index_unpack_vector($partial{ $c->{'id'} }{'vector_f32'});
			if (ref $vec eq 'ARRAY' && @{$vec}) {
				$c->{'vector'} = pack('f*', @{$vec});
				$c->{'dim'} = scalar @{$vec};
				$dim ||= $c->{'dim'};
				next;
			}
			push @need, $i;
			push @texts, $c->{'text'};
		}
		else {
			push @need, $i;
			push @texts, $c->{'text'};
		}
	}

	if ($backend ne 'lexical' && @need) {
		my $batch = int($opts->{'batch'} // 32);
		$batch = 1 if $batch < 1;
		$batch = 256 if $batch > 256;
		for (my $i = 0; $i < @texts; $i += $batch) {
			# A long embedding batch inside the evaluation loop must renew its
			# resident lease; the master owns that lease, not this worker.
			&subs::subprocessor_keepalive();
			my $last = $i + $batch - 1 < $#texts ? $i + $batch - 1 : $#texts;
			my @slice = @texts[$i .. $last];
			my $emb = &_semantic_embed(\@slice, $model, {
				batch => scalar @slice,
				request_timeout => ($opts->{'request_timeout'} // 300),
				connect_timeout => ($opts->{'connect_timeout'} // 8),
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
				my $c = $chunks->[$idx];
				$partial{ $c->{'id'} } = {
					text_hash => $c->{'hash'}, dim => $c->{'dim'},
					vector_f32 => &_memory_index_pack_vector(\@vec),
				};
			}
			&_memory_index_partial_write($path, $backend, $model, \%partial);
			&subs::subprocessor_keepalive();
		}
	}

	$dbh->begin_work;
	my $ins = $dbh->prepare('insert or replace into chunk (id, source, uuid, app, ts, seq, title, title_words, excerpt, words, text_hash, dim, vector) values (?,?,?,?,?,?,?,?,?,?,?,?,?)');
	my $same_row = sub {
		my ($c, $o) = @_;
		return 0 unless ref $o eq 'HASH';
		return 0 if $backend ne 'lexical'
			&& !(defined $o->{'vector'} && length $o->{'vector'});
		return 0 unless ($o->{'source'} // '') eq ($c->{'source'} // '')
			&& ($o->{'uuid'} // '') eq ($c->{'uuid'} // '')
			&& ($o->{'app'} // '') eq ($c->{'app'} // '')
			&& int($o->{'ts'} // 0) == int($c->{'ts'} // 0)
			&& int($o->{'seq'} // 0) == int($c->{'seq'} // 0)
			&& ($o->{'title'} // '') eq ($c->{'title'} // '')
			&& ($o->{'title_words'} // '') eq ($c->{'title_words'} // '')
			&& ($o->{'excerpt'} // '') eq ($c->{'excerpt'} // '')
			&& ($o->{'words'} // '') eq ($c->{'words'} // '')
			&& ($o->{'text_hash'} // '') eq ($c->{'hash'} // '')
			&& int($o->{'dim'} // 0) == int($c->{'dim'} // 0);
	};
	my $n = 0;
	my (%current_ids, %record_keys, @changed_ids, @changed_rows, @written);
	foreach my $c ( @{$chunks} ) {
		next unless defined $c->{'vector'} || $backend eq 'lexical';
		$current_ids{ $c->{'id'} } = 1;
		$record_keys{ ($c->{'source'} // '') . ':' . ($c->{'uuid'} // '') } = 1;
		push @written, $c;
		$n++;
		my $old = $existing{ $c->{'id'} };
		next if $old && $same_row->($c, $old);
		$ins->execute(
			$c->{'id'}, $c->{'source'}, $c->{'uuid'}, $c->{'app'}, $c->{'ts'}, $c->{'seq'},
			$c->{'title'}, $c->{'title_words'}, $c->{'excerpt'}, $c->{'words'}, $c->{'hash'},
			$c->{'dim'} // 0, ($c->{'vector'} // '')
		);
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

	my $fts = 0;
	if (&_memory_index_fts_present($dbh)) {
		my @fts_rows = @changed_rows;
		my @fts_delete = (@changed_ids, @removed_ids);
		if ($n > 0) {
			my $fts_count = $dbh->selectrow_array('select count(*) from chunk_fts') // 0;
			if ($fts_count == 0) { @fts_rows = @written; @fts_delete = @removed_ids; }
		}
		my $del_fts = $dbh->prepare('delete from chunk_fts where id = ?');
		my $ok_fts = $del_fts ? 1 : 0;
		if ($del_fts) {
			for my $id (@fts_delete) {
				unless ($del_fts->execute($id)) { $ok_fts = 0; last; }
			}
			$del_fts->finish;
		}
		my $fins = $ok_fts ? $dbh->prepare('insert into chunk_fts (id, source, app, title, words) values (?,?,?,?,?)') : undef;
		if ($fins) {
			$fts = 1;
			foreach my $c ( @fts_rows ) {
				unless ($fins->execute($c->{'id'}, $c->{'source'} // '', $c->{'app'} // '', $c->{'title'} // '', $c->{'words'} // '')) {
					$fts = 0;
					last;
				}
			}
			$fins->finish;
		}
	}

	my %meta = (
		model => $model, backend => $backend, count => $n, dim => $dim,
		records => scalar(keys %record_keys),
		built_at => &rightNow(), source_watermark => &memory_index_source_watermark($opts),
		version => $MEMORY_INDEX_VERSION, fts => $fts,
	);
	foreach my $k ( sort keys %meta ) {
		$dbh->do('insert or replace into meta (k,v) values (?,?)', undef, $k, $meta{$k});
	}
	$dbh->commit;
	$dbh->disconnect;
	unlink &_memory_index_partial_path($path);
	%MEMORY_INDEX_EMBED_CACHE = ();
	@MEMORY_INDEX_EMBED_CACHE_ORDER = ();
	%MEMORY_INDEX_SCHEMA_CACHE = ();
	return {
		ok => 1, path => $path, model => $model, backend => $backend, count => $n,
		embedded => scalar @need, dim => $dim, seconds => time - $started, fts => $fts,
	};
}

# One record, read live, under the same visibility rules the rest of the
# house uses. The index only points here; it never supplies the answer text.
sub memory_index_record_text {
	my ($source, $uuid, $opts) = @_;
	$opts = {} unless ref $opts eq 'HASH';
	$source = '' unless defined $source;
	$uuid = '' unless defined $uuid;
	return { ok => 0, hidden => 1 } unless length $uuid;
	my $device = $opts->{'device'} // '';
	my $deleted = eval { &notes_delete_marker() } || 'deleting';
	if ($source eq 'note') {
		my $row = eval { &db_query('select uuid, app, timestamp, text, ost from notes where uuid = ?', $uuid)->hash };
		return { ok => 0, hidden => 1 } unless ref $row eq 'HASH';
		return { ok => 0, hidden => 1 } if (($row->{'ost'} // '') eq $deleted);
		my $app = $row->{'app'} // '';
		return { ok => 0, hidden => 1 } if length $app && &app_hidden_now($app);
		my $text = $row->{'text'} // '';
		return { ok => 0, hidden => 1 } unless &memory_index_readable($text);
		return {
			ok => 1, source => 'note', uuid => $uuid, app => $app,
			ts => 0 + ($row->{'timestamp'} // 0),
			title => &memory_index_title($text, $app || 'note'),
			text => $text, excerpt => &memory_index_excerpt($text),
			when => &memory_index_when($row->{'timestamp'}),
		};
	}
	if ($source eq 'appointment') {
		my $row = eval { &db_query('select * from appointments where uuid = ?', $uuid)->hash };
		return { ok => 0, hidden => 1 } unless ref $row eq 'HASH';
		return { ok => 0, hidden => 1 } if (($row->{'ost'} // '') eq $deleted);
		my $app = $row->{'app'} // '';
		return { ok => 0, hidden => 1 } if length $app && &app_hidden_now($app);
		if (&appointment_private_now($row)) {
			my $open = eval { &private_reachable_now() } && eval { &private_revealed($device) };
			return { ok => 0, hidden => 1 } unless $open;
		}
		my $text = join(' ', grep { defined && length } (
			$row->{'notes'}, $row->{'start_notes'}, $row->{'end_notes'}
		));
		$text =~ s/\s+/ /g;
		$text =~ s/^\s+|\s+$//g;
		return { ok => 0, hidden => 1 } unless &memory_index_readable($text);
		return {
			ok => 1, source => 'appointment', uuid => $uuid, app => $app,
			ts => 0 + ($row->{'timestamp'} // 0),
			title => &memory_index_title($text, ($row->{'type'} // '') || $app || 'appointment'),
			text => $text, excerpt => &memory_index_excerpt($text),
			when => &memory_index_when($row->{'timestamp'}),
		};
	}
	return { ok => 0, hidden => 1 };
}

# Query by meaning. The score is the same hybrid shape the code index uses:
# cosine, the query's own words, and (when FTS5 is present) BM25. A model
# outage degrades to the lexical half rather than failing the turn.
# Read a bounded set of matched records live in two queries (one per source),
# under the same visibility and privacy rules as memory_index_record_text.
# Returns key => live row hash; a missing key means hidden or unreadable.
sub _memory_index_live_batch {
	my ($rows, $opts) = @_;
	$opts = {} unless ref $opts eq 'HASH';
	my $device = $opts->{'device'} // '';
	my $deleted = eval { &notes_delete_marker() } || 'deleting';
	my (%want_note, %want_appt);
	foreach my $r ( @{$rows || []} ) {
		my $uuid = $r->{'uuid'} // '';
		next unless length $uuid;
		my $source = $r->{'source'} // '';
		$want_note{$uuid} = 1 if $source eq 'note';
		$want_appt{$uuid} = 1 if $source eq 'appointment';
	}
	my %out;
	return \%out unless %want_note || %want_appt;
	my $zone = eval { &clock_zone_house() } || 'UTC';
	if (%want_note) {
		my @ids = sort keys %want_note;
		for (my $i = 0; $i < @ids; $i += 400) {
			my $last = $i + 399 < $#ids ? $i + 399 : $#ids;
			my @slice = @ids[$i .. $last];
			my $ph = join(',', ('?') x scalar @slice);
			my $found = eval {
				&db_query("select uuid, app, timestamp, text, ost from notes where uuid in ($ph)", @slice)->hashes
			} || [];
			foreach my $row ( @{$found} ) {
				next unless ref $row eq 'HASH';
				my $uuid = $row->{'uuid'} // '';
				next unless length $uuid;
				next if ($row->{'ost'} // '') eq $deleted;
				my $app = $row->{'app'} // '';
				next if length $app && &app_hidden_now($app);
				my $text = $row->{'text'} // '';
				next unless &memory_index_readable($text);
				$out{'note:' . $uuid} = {
					ok => 1, source => 'note', uuid => $uuid, app => $app,
					ts => 0 + ($row->{'timestamp'} // 0),
					title => &memory_index_title($text, $app || 'note'),
					text => $text, excerpt => &memory_index_excerpt($text),
					when => &memory_index_when($row->{'timestamp'}, $zone),
				};
			}
		}
	}
	if (%want_appt) {
		my $private_ok = (eval { &private_reachable_now() } && eval { &private_revealed($device) }) ? 1 : 0;
		my @ids = sort keys %want_appt;
		for (my $i = 0; $i < @ids; $i += 400) {
			my $last = $i + 399 < $#ids ? $i + 399 : $#ids;
			my @slice = @ids[$i .. $last];
			my $ph = join(',', ('?') x scalar @slice);
			my $found = eval {
				&db_query("select * from appointments where uuid in ($ph)", @slice)->hashes
			} || [];
			foreach my $row ( @{$found} ) {
				next unless ref $row eq 'HASH';
				my $uuid = $row->{'uuid'} // '';
				next unless length $uuid;
				next if ($row->{'ost'} // '') eq $deleted;
				my $app = $row->{'app'} // '';
				next if length $app && &app_hidden_now($app);
				next if &appointment_private_now($row) && !$private_ok;
				my $text = join(' ', grep { defined && length } (
					$row->{'notes'}, $row->{'start_notes'}, $row->{'end_notes'}
				));
				$text =~ s/\s+/ /g;
				$text =~ s/^\s+|\s+$//g;
				next unless &memory_index_readable($text);
				$out{'appointment:' . $uuid} = {
					ok => 1, source => 'appointment', uuid => $uuid, app => $app,
					ts => 0 + ($row->{'timestamp'} // 0),
					title => &memory_index_title($text, ($row->{'type'} // '') || $app || 'appointment'),
					text => $text, excerpt => &memory_index_excerpt($text),
					when => &memory_index_when($row->{'timestamp'}, $zone),
				};
			}
		}
	}
	return \%out;
}

sub memory_index_query {
	my ($text, $opts) = @_;
	$opts = {} unless ref $opts eq 'HASH';
	$text = '' unless defined $text;
	$text =~ s/^\s+|\s+$//g;
	return { ok => 0, error => 'no query' } unless length $text;
	my $path = $opts->{'path'} // &memory_index_path();
	my $dbh = &_memory_index_db($path, 0);
	return { ok => 0, error => 'the memory index is not built', path => $path } unless $dbh;
	my $meta = $dbh->selectall_arrayref('select k, v from meta', { Slice => {} }) || [];
	my %m = map { $_->{'k'} => $_->{'v'} } @{$meta};
	my $model = $m{'model'} // &memory_index_model();
	my $backend = lc($opts->{'backend'} // $m{'backend'} // 'ollama');
	$backend = 'lexical' if lc($opts->{'backend'} // '') eq 'lexical';
	my $limit = int($opts->{'limit'} // $MEMORY_INDEX_LIMIT);
	$limit = 1 if $limit < 1;
	$limit = 20 if $limit > 20;
	my $min_score = defined $opts->{'min_score'} ? $opts->{'min_score'} + 0 : 0;
	my $schema = &_memory_index_schema($dbh, $path);
	my $title_col = $schema->{'has_title_words'} ? ', title_words' : '';
	my $rows = $dbh->selectall_arrayref(
		'select id, source, uuid, app, ts, seq, title, excerpt, words, dim' . $title_col . ' from chunk',
		{ Slice => {} }) || [];
	my @terms = grep { length } split /\s+/, &memory_index_words($text, $MEMORY_INDEX_QUERY_WORDS);
	my %bm25;
	if ($schema->{'fts'}) {
		my $match = &_memory_index_fts_match(\@terms);
		if (length $match) {
			my $frows = $dbh->selectall_arrayref(
				'select id, bm25(chunk_fts) as rank from chunk_fts where chunk_fts match ?',
				{ Slice => {} }, $match) || [];
			foreach my $f ( @{$frows} ) {
				next unless defined $f->{'id'} && defined $f->{'rank'};
				my $v = -$f->{'rank'};
				$bm25{ $f->{'id'} } = $v if !exists $bm25{ $f->{'id'} } || $v > $bm25{ $f->{'id'} };
			}
		}
	}
	if (!@{$rows}) {
		$dbh->disconnect();
		return { ok => 1, model => $model, backend => $backend, matches => [] };
	}

	my @query_vec;
	my $degraded = 0;
	if ($backend ne 'lexical') {
		my $emb = &_memory_index_embed_cached([$text], $model, { batch => 1, request_timeout => 30, connect_timeout => 8 });
		if (ref $emb eq 'HASH' && $emb->{'ok'}) {
			@query_vec = map { 0 + $_ } @{ $emb->{'embeddings'}[0] || [] };
			&_semantic_normalize(\@query_vec);
		}
		else {
			$degraded = 1;
		}
	}

	# IDF-weighted lexical analysis over the row set; title words come first in
	# the haystack so a title match is the stronger signal.
	my %title_cache;
	my $nrows = scalar @{$rows};
	my @df = (0) x scalar @terms;
	foreach my $row ( @{$rows} ) {
		my $tw = $row->{'title_words'};
		unless (defined $tw) {
			my $title = $row->{'title'} // '';
			$tw = $title_cache{$title};
			unless (defined $tw) {
				$tw = &memory_index_words($title);
				$title_cache{$title} = $tw;
			}
		}
		my $hay = ' ' . $tw . ' ' . ($row->{'words'} // '') . ' ';
		my $tw_end = length($tw) + 2;
		my (@hits, $title_hits);
		$title_hits = 0;
		for my $ti (0 .. $#terms) {
			my $pos = index($hay, " $terms[$ti] ");
			next if $pos < 0;
			push @hits, $ti;
			$df[$ti]++;
			$title_hits++ if $pos < $tw_end;
		}
		$row->{'__hits'} = \@hits;
		$row->{'__title_hits'} = $title_hits;
	}
	my @idf = map {
		$df[$_] > 0 ? log(1 + ($nrows - $df[$_] + 0.5) / ($df[$_] + 0.5)) : 0
	} 0 .. $#terms;
	my $idf_total = 0;
	$idf_total += $_ for @idf;
	my $lex_signal = $idf_total > 0 ? 1 : 0;
	my $term_count = scalar @terms;
	foreach my $row ( @{$rows} ) {
		my $sum = 0;
		$sum += $idf[$_] for @{ $row->{'__hits'} || [] };
		my $base = $idf_total > 0 ? $sum / $idf_total : 0;
		my $title_share = $term_count > 0 ? (($row->{'__title_hits'} // 0) / $term_count) : 0;
		$row->{'__lex'} = $base > 0 ? $base + (1 - $base) * 0.15 * $title_share : 0;
	}

	my (%lex_rank, %bm_rank, %vec_rank);
	my @lex_order = sort {
		($rows->[$b]{'__lex'} // 0) <=> ($rows->[$a]{'__lex'} // 0)
			|| ($rows->[$a]{'id'} // '') cmp ($rows->[$b]{'id'} // '')
	} grep { ($rows->[$_]{'__lex'} // 0) > 0 } 0 .. $#$rows;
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

	my $lex_only = ($backend eq 'lexical' || !@query_vec) ? 1 : 0;
	my %best;
	my $remember = sub {
		my ($row, $score) = @_;
		return if $score <= 0 || $score < $min_score;
		my $key = ($row->{'source'} // '') . ':' . ($row->{'uuid'} // '');
		if (!$best{$key} || $score > $best{$key}{'score'}) {
			$best{$key} = { %{$row}, score => $score };
		}
	};
	if ($lex_only) {
		$dbh->disconnect();
		foreach my $row ( @{$rows} ) {
			$remember->($row, $row->{'__lex'} // 0);
		}
	}
	else {
		my @cand;
		if (@{$rows} > $MEMORY_INDEX_CANDIDATE_CAP && ($lex_signal || @bm_order)) {
			my $half = int($MEMORY_INDEX_CANDIDATE_CAP / 2);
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
			@cand = @{$rows};
		}
		# Fetch vectors only for the candidates; PDL does the matrix product
		# when it is installed.
		my %vec_by_id;
		my @cand_ids = map { $_->{'id'} } @cand;
		for (my $i = 0; $i < @cand_ids; $i += 400) {
			my $last = $i + 399 < $#cand_ids ? $i + 399 : $#cand_ids;
			my @slice = @cand_ids[$i .. $last];
			my $ph = join(',', ('?') x scalar @slice);
			my $vrows = $dbh->selectall_arrayref(
				"select id, dim, vector from chunk where id in ($ph)",
				{ Slice => {} }, @slice) || [];
			$vec_by_id{ $_->{'id'} } = $_ for grep { ref $_ eq 'HASH' } @{$vrows};
		}
		$dbh->disconnect();
		my @valid;
		foreach my $row ( @cand ) {
			my $v = $vec_by_id{ $row->{'id'} };
			next unless $v && (($v->{'dim'} // 0) == scalar @query_vec) && length($v->{'vector'} // '');
			my @vec = $MEMORY_INDEX_DECODE_VECTOR_BLOB->($v->{'vector'});
			next unless @vec && @vec == @query_vec;
			push @valid, [ $row, \@vec ];
		}
		if (!@valid) {
			foreach my $row ( @{$rows} ) {
				$remember->($row, $row->{'__lex'} // 0);
			}
		}
		else {
			my @dots;
			my $done = 0;
			if (&_memory_index_pdl_available()) {
				my $d = eval {
					my $mat = pdl([ map { $_->[1] } @valid ]);
					my $v = pdl([ map { [$_] } @query_vec ]);
					[ ($mat x $v)->list ];
				};
				if (ref $d eq 'ARRAY' && @$d == @valid) { @dots = @$d; $done = 1; }
			}
			unless ($done) {
				for my $i (0 .. $#valid) {
					my $vec = $valid[$i][1];
					my $sum = 0;
					$sum += $vec->[$_] * $query_vec[$_] for 0 .. $#query_vec;
					$dots[$i] = $sum;
				}
			}
			my @vorder = sort {
				($dots[$b] // 0) <=> ($dots[$a] // 0)
					|| ($valid[$a][0]{'id'} // '') cmp ($valid[$b][0]{'id'} // '')
			} 0 .. $#valid;
			my ($last, $last_rank);
			for my $i (0 .. $#vorder) {
				my $r = $vorder[$i];
				my $id = $valid[$r][0]{'id'} // '';
				my $v = $dots[$r] // 0;
				if (defined $last && abs($v - $last) <= 0.01) {
					$vec_rank{$id} = $last_rank;
				}
				else {
					$vec_rank{$id} = $i;
					$last_rank = $i;
					$last = $v;
				}
			}
			my $RRF_K = 60;
			my %weight = keys %bm_rank
				? ( vec => 0.4, lex => 0.3, bm25 => 0.3 )
				: ( vec => 0.6, lex => 0.4 );
			$weight{'lex'} = 0 unless $lex_signal;
			$weight{'bm25'} = 0 unless keys %bm_rank;
			my $max_rrf = 0;
			$max_rrf += ($weight{$_} / ($RRF_K + 1)) for grep { $weight{$_} > 0 } qw(vec lex bm25);
			$max_rrf = 1 unless $max_rrf > 0;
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
				$remember->($row, $rrf / $max_rrf);
			}
		}
	}
	my @ordered = sort {
		$b->{'score'} <=> $a->{'score'} || ($b->{'ts'} // 0) <=> ($a->{'ts'} // 0)
	} values %best;
	my @out;
	my $allow_index_text = $opts->{'allow_index_text'} ? 1 : 0;
	my $i = 0;
	while ($i < @ordered && @out < $limit) {
		my $last = $i + 49 < $#ordered ? $i + 49 : $#ordered;
		my @batch = @ordered[$i .. $last];
		$i = $last + 1;
		my $live_map = &_memory_index_live_batch(\@batch, { device => ($opts->{'device'} // '') });
		foreach my $row ( @batch ) {
			last if @out >= $limit;
			my $key = ($row->{'source'} // '') . ':' . ($row->{'uuid'} // '');
			my $live = $live_map->{$key};
			if (ref $live ne 'HASH' || !$live->{'ok'}) {
				# A test or benchmark over an explicit document list has no live row
				# to read. That seam may use the indexed excerpt; a real build never
				# does, so a stale or hidden record cannot be named.
				next unless $allow_index_text;
				$live = {
					ok => 1, source => $row->{'source'}, uuid => $row->{'uuid'},
					app => $row->{'app'}, ts => $row->{'ts'}, title => $row->{'title'},
					excerpt => $row->{'excerpt'}, when => &memory_index_when($row->{'ts'}),
				};
			}
			push @out, {
				source => $live->{'source'}, uuid => $live->{'uuid'}, app => $live->{'app'},
				ts => $live->{'ts'},
				title => ($live->{'title'} // ''),
				excerpt => ($live->{'excerpt'} // ''),
				when => $live->{'when'}, score => $row->{'score'},
			};
		}
	}
	return {
		ok => 1, model => $model, backend => $backend, path => $path,
		degraded => ($degraded ? 1 : 0), matches => \@out,
	};
}

sub memory_index_report {
	my ($opts) = @_;
	$opts = {} unless ref $opts eq 'HASH';
	my $path = $opts->{'path'} // &memory_index_path();
	my $dbh = &_memory_index_db($path, 0);
	return { ok => 0, path => $path, error => 'not built' } unless $dbh;
	my $meta = $dbh->selectall_arrayref('select k, v from meta', { Slice => {} }) || [];
	my %m = map { $_->{'k'} => $_->{'v'} } @{$meta};
	my $count = defined $m{'count'} ? 0 + $m{'count'} : 0;
	unless (defined $m{'count'}) {
		($count) = $dbh->selectrow_array('select count(*) from chunk');
	}
	my $records = defined $m{'records'} ? 0 + $m{'records'} : undef;
	unless (defined $records) {
		($records) = $dbh->selectrow_array("select count(distinct source || ':' || uuid) from chunk");
	}
	my $fts = &_memory_index_fts_present($dbh);
	$dbh->disconnect;
	return {
		ok => 1, path => $path, %m, chunks => ($count + 0), records => ($records + 0),
		fts_table => $fts,
	};
}

sub memory_index_due {
	my ($opts) = @_;
	$opts = {} unless ref $opts eq 'HASH';
	my $report = &memory_index_report($opts);
	return 1 unless ref $report eq 'HASH' && $report->{'ok'};
	return 1 if (($report->{'model'} // '') ne &memory_index_model());
	return 1 if (($report->{'version'} // 0) + 0) != $MEMORY_INDEX_VERSION;
	return 1 if ($report->{'chunks'} // 0) == 0;
	my $source = &memory_index_source_watermark($opts);
	my $built = 0 + ($report->{'source_watermark'} // 0);
	return $source > $built ? 1 : 0;
}

# The slow-loop tick. The lock is non-blocking so a build already running is
# left alone; the build is incremental, so a failed attempt is cheap to retry.
sub memory_index_tick {
	my ($opts) = @_;
	$opts = {} unless ref $opts eq 'HASH';
	return 0 unless &memory_index_enabled();
	return 0 unless &memory_index_due($opts);
	my $path = $opts->{'path'} // &memory_index_path();
	my $lock_path = dirname($path) . '/memory_index.lock';
	my $lock;
	unless (open($lock, '>>', $lock_path)) { return 0; }
	unless (flock($lock, LOCK_EX() | LOCK_NB())) {
		close($lock);
		return 0;
	}
	my $built = eval { &memory_index_build($opts) };
	my $ok = (ref $built eq 'HASH' && $built->{'ok'}) ? 1 : 0;
	eval { flock($lock, LOCK_UN()) };
	close($lock);
	return $ok;
}

# One retrieval-seam item from a memory query match (jawnql slice 11, job
# 00000872): a stable pointer (`note:<uuid>` / `appointment:<uuid>`) plus the
# live title and excerpt. memory_index_query already re-reads each record live
# through memory_index_record_text, so tombstoned, private-app, hidden and
# sealed/unreadable rows are excluded before a match reaches this seam.
sub memory_index_retrieval_item {
	my ($m) = @_;
	return undef unless ref $m eq 'HASH';
	my $source = defined $m->{'source'} ? "$m->{'source'}" : '';
	my $uuid = defined $m->{'uuid'} ? "$m->{'uuid'}" : '';
	return undef unless length $source && length $uuid;
	return {
		index => 'memory', pointer => "$source:$uuid",
		source => $source, uuid => $uuid,
		app => ($m->{'app'} // ''), ts => 0 + ($m->{'ts'} || 0),
		title => ($m->{'title'} // ''), excerpt => ($m->{'excerpt'} // ''),
		when => $m->{'when'}, score => 0 + ($m->{'score'} || 0),
	};
}

# The Guide/voice retrieval seam (jawnql slice 11, job 00000872): a uniform
# pointer/excerpt list over memory_index_query. The native jawnql retrieval API
# replaces the query behind the same pointer shape.
sub memory_index_retrieve {
	my ($text, %opts) = @_;
	my $service = &subs::retrieval_service_query('memory', $text, \%opts,
		\&memory_index_retrieval_item);
	if ($service) {
		# The bridge only points: re-read each bridge hit live under the same
		# visibility/privacy rules memory_index_query uses, dropping a hidden,
		# private, sealed or deleted record and refreshing title/excerpt/ts.
		my $live = &_memory_index_live_batch($service->{'pointers'}, {
			device => ($opts{'device'} // ''),
		});
		my @kept;
		for my $item ( @{ $service->{'pointers'} || [] } ) {
			next unless ref $item eq 'HASH';
			my $key = ($item->{'source'} // '') . ':' . ($item->{'uuid'} // '');
			my $row = $live->{$key};
			next unless ref $row eq 'HASH';
			my $app = $row->{'app'} // '';
			next if length $app && &app_private_now($app);
			$item->{'app'} = $app;
			$item->{'ts'} = 0 + ($row->{'ts'} || 0);
			$item->{'title'} = $row->{'title'} if defined $row->{'title'};
			$item->{'excerpt'} = $row->{'excerpt'} if defined $row->{'excerpt'};
			$item->{'when'} = $row->{'when'} if defined $row->{'when'};
			push @kept, $item;
		}
		$service->{'pointers'} = \@kept;
		return $service;
	}
	my $res = &memory_index_query($text, \%opts);
	unless (ref $res eq 'HASH' && $res->{'ok'}) {
		my $err = (ref $res eq 'HASH' && defined $res->{'error'}) ? "$res->{'error'}" : 'query failed';
		return { ok => 0, index => 'memory', error => $err };
	}
	my @pointers;
	foreach my $m ( @{ $res->{'matches'} || [] } ) {
		my $item = &memory_index_retrieval_item($m);
		push @pointers, $item if $item;
	}
	@pointers = @{ &subs::retrieval_filter_items(\@pointers, \%opts) };
	return {
		ok => 1, index => 'memory', model => $res->{'model'}, backend => $res->{'backend'},
		degraded => ($res->{'degraded'} ? 1 : 0), pointers => \@pointers,
	};
}

1;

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

our $MEMORY_INDEX_MODEL       = 'granite-embedding:278m';
our $MEMORY_INDEX_VERSION     = 2;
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

# The index stores text an agent can retrieve, so the stored chunk and any
# excerpt returned from a live row go through the same fixed-label filter.
my $MEMORY_INDEX_PRIVACY_FILE = do { my $f = __FILE__; $f =~ s{/[^/]+$}{}; "$f/PrivacyFilter.pm" };
sub _memory_index_privacy_state {
	return undef unless -f $MEMORY_INDEX_PRIVACY_FILE;
	unless (defined &subs::privacy_filter_index_state) {
		eval { require $MEMORY_INDEX_PRIVACY_FILE; 1 } or return undef;
	}
	return eval { subs::privacy_filter_index_state() };
}
sub _memory_index_privacy_text {
	my ($state, $text) = @_;
	return $text unless defined $text && !ref $text && length $text;
	# Fail closed: without a usable state or when the filter dies, never hand
	# the raw text back to a caller that will store or show it.
	return '[redacted]' unless ref $state eq 'HASH';
	my $out = eval { &subs::privacy_filter_apply($state, $text) };
	return defined $out ? $out : '[redacted]';
}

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
	my ($ts) = @_;
	return '' unless defined $ts && "$ts" =~ /^\d+$/;
	my $zone = eval { &clock_zone_house() } || 'UTC';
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
	my $privacy_state = _memory_index_privacy_state();
	foreach my $doc ( @docs ) {
		next unless length($doc->{'uuid'} // '');
		my $header = $doc->{'source'} eq 'appointment'
			? 'Appointment ' . ($doc->{'app'} || 'record')
				. (length($doc->{'type'} // '') ? ' (' . $doc->{'type'} . ')' : '')
				. ' on ' . (&memory_index_when($doc->{'ts'}) || 'an unknown date') . ': '
			: 'Note' . (length($doc->{'app'} // '') ? ' (' . $doc->{'app'} . ')' : '')
				. ' on ' . (&memory_index_when($doc->{'ts'}) || 'an unknown date') . ': ';
		$header = _memory_index_privacy_text($privacy_state, $header);
		my $doc_title = _memory_index_privacy_text($privacy_state, $doc->{'title'} // '');
		my $doc_text = _memory_index_privacy_text($privacy_state, $doc->{'text'});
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
		$dbh->do('create table if not exists chunk (id text primary key, source text, uuid text, app text, ts int, seq int, title text, excerpt text, words text, text_hash text, dim int, vector blob)');
		$dbh->do('create table if not exists meta (k text primary key, v text)');
		# The FTS5 mirror is optional. An engine without FTS5 still builds the
		# vector index; the query keeps its cosine+lexical score.
		eval {
			$dbh->do("create virtual table if not exists chunk_fts using fts5(id, source, app, title, words, tokenize='unicode61')");
			1;
		};
	}
	return $dbh;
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
	my $rows = $dbh->selectall_arrayref('select id, text_hash, dim, vector from chunk', { Slice => {} }) || [];
	foreach my $row ( @{$rows} ) {
		next unless defined $row->{'vector'} && length $row->{'vector'};
		$existing{ $row->{'id'} } = $row;
	}
	my ($meta_model) = $dbh->selectrow_array('select v from meta where k = ?', undef, 'model');
	my ($meta_backend) = $dbh->selectrow_array('select v from meta where k = ?', undef, 'backend');
	if ((defined $meta_model && length $meta_model && $meta_model ne $model)
		|| (defined $meta_backend && length $meta_backend && $meta_backend ne $backend)) {
		%existing = ();
	}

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
		if ($old && ($old->{'text_hash'} // '') eq $c->{'hash'}) {
			$c->{'vector'} = $old->{'vector'};
			$c->{'dim'} = $old->{'dim'};
			$dim ||= ($old->{'dim'} // 0);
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
			}
			&subs::subprocessor_keepalive();
		}
	}

	$dbh->begin_work;
	$dbh->do('delete from chunk');
	my $ins = $dbh->prepare('insert or replace into chunk (id, source, uuid, app, ts, seq, title, excerpt, words, text_hash, dim, vector) values (?,?,?,?,?,?,?,?,?,?,?,?)');
	my $n = 0;
	my @written;
	foreach my $c ( @{$chunks} ) {
		next unless defined $c->{'vector'} || $backend eq 'lexical';
		$ins->execute(
			$c->{'id'}, $c->{'source'}, $c->{'uuid'}, $c->{'app'}, $c->{'ts'}, $c->{'seq'},
			$c->{'title'}, $c->{'excerpt'}, $c->{'words'}, $c->{'hash'},
			$c->{'dim'} // 0, ($c->{'vector'} // '')
		);
		push @written, $c;
		$n++;
	}
	$ins->finish;

	my $fts = 0;
	if (defined $dbh->do('delete from chunk_fts')) {
		my $fins = $dbh->prepare('insert into chunk_fts (id, source, app, title, words) values (?,?,?,?,?)');
		if ($fins) {
			$fts = 1;
			foreach my $c ( @written ) {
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
		built_at => &rightNow(), source_watermark => &memory_index_source_watermark($opts),
		version => $MEMORY_INDEX_VERSION, fts => $fts,
	);
	foreach my $k ( sort keys %meta ) {
		$dbh->do('insert or replace into meta (k,v) values (?,?)', undef, $k, $meta{$k});
	}
	$dbh->commit;
	$dbh->disconnect;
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
	my $privacy_state = _memory_index_privacy_state();
	$text = _memory_index_privacy_text($privacy_state, $text);
	my $rows = $dbh->selectall_arrayref('select id, source, uuid, app, ts, seq, title, excerpt, words, dim, vector from chunk', { Slice => {} }) || [];
	my $fts = &_memory_index_fts_present($dbh);
	my %bm25;
	if ($fts) {
		my @terms = split /\s+/, &memory_index_words($text, $MEMORY_INDEX_QUERY_WORDS);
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
	$dbh->disconnect();
	return { ok => 1, model => $model, backend => $backend, matches => [] } unless @{$rows};

	my @query_vec;
	my $degraded = 0;
	if ($backend ne 'lexical') {
		my $emb = &_semantic_embed([$text], $model, { batch => 1, request_timeout => 30, connect_timeout => 8 });
		if (ref $emb eq 'HASH' && $emb->{'ok'}) {
			@query_vec = map { 0 + $_ } @{ $emb->{'embeddings'}[0] || [] };
			&_semantic_normalize(\@query_vec);
		}
		else {
			$degraded = 1;
		}
	}
	my @terms = grep { length } split /\s+/, &memory_index_words($text, $MEMORY_INDEX_QUERY_WORDS);
	my %term = map { $_ => 1 } @terms;
	my ($bm_min, $bm_max);
	if (%bm25) {
		$bm_min = $bm_max = (values %bm25)[0];
		foreach my $v ( values %bm25 ) {
			$bm_min = $v if $v < $bm_min;
			$bm_max = $v if $v > $bm_max;
		}
	}
	my %best;
	foreach my $row ( @{$rows} ) {
		my $cos = 0;
		if (@query_vec && ($row->{'dim'} // 0) == scalar @query_vec && length($row->{'vector'} // '')) {
			my @vec = unpack('f*', $row->{'vector'});
			if (@vec == @query_vec) {
				for my $i ( 0 .. $#query_vec ) { $cos += $vec[$i] * $query_vec[$i] }
			}
		}
		my %have = map { $_ => 1 } split /\s+/, ($row->{'words'} // '');
		my $hit = 0;
		foreach my $t ( @terms ) { $hit++ if $have{$t} }
		my $lex = @terms ? $hit / scalar @terms : 0;
		my $score;
		if ($backend eq 'lexical' || (!@query_vec && $degraded)) {
			$score = $lex;
		}
		elsif ($fts && %bm25) {
			my $bn = 0;
			if (defined $bm_max && exists $bm25{ $row->{'id'} }) {
				$bn = ($bm_max > $bm_min)
					? ($bm25{ $row->{'id'} } - $bm_min) / ($bm_max - $bm_min)
					: 1;
			}
			$score = 0.6 * $cos + 0.2 * $lex + 0.2 * $bn;
		}
		else {
			$score = 0.75 * $cos + 0.25 * $lex;
		}
		next if $score <= 0;
		next if $score < $min_score;
		my $key = ($row->{'source'} // '') . ':' . ($row->{'uuid'} // '');
		if (!$best{$key} || $score > $best{$key}{'score'}) {
			$best{$key} = { %{$row}, score => $score };
		}
	}
	my @ordered = sort {
		$b->{'score'} <=> $a->{'score'} || ($b->{'ts'} // 0) <=> ($a->{'ts'} // 0)
	} values %best;
	my @out;
	my $allow_index_text = $opts->{'allow_index_text'} ? 1 : 0;
	foreach my $row ( @ordered ) {
		last if @out >= $limit;
		my $live = &memory_index_record_text($row->{'source'}, $row->{'uuid'}, {
			device => ($opts->{'device'} // ''),
		});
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
			title => _memory_index_privacy_text($privacy_state, $live->{'title'} // ''),
			excerpt => _memory_index_privacy_text($privacy_state, $live->{'excerpt'} // ''),
			when => $live->{'when'}, score => $row->{'score'},
		};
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
	my ($count) = $dbh->selectrow_array('select count(*) from chunk');
	my ($records) = $dbh->selectrow_array("select count(distinct source || ':' || uuid) from chunk");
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

1;

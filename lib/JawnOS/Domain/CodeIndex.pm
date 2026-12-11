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
our $CODE_INDEX_MAX_CHARS = 4000;
our $CODE_INDEX_LIMIT = 8;

# The coding agent's surface. A full tree is a background build; the benchmark
# and the first A/B use this scope so both sides see the same corpus.
our @CODE_INDEX_DEFAULT = qw(
	lib/JawnOS/Domain
	lib/JawnOS/Manager/Part29.pm
	perl/crew.pl
	perl/help.pl
	public/js/manager/thejawn_companion.js
	public/js/manager/coding.js
);

sub code_index_path {
	my $dir = eval { &runtime_dir() };
	$dir = '.' unless defined $dir && length $dir;
	return $dir . '/code_index.db';
}

sub code_index_model {
	my $m = eval { &setting_grabber({ app => 'mail', setting => 'code_index_model' }) };
	return (defined $m && length $m) ? $m : $CODE_INDEX_MODEL;
}

# Off unless a person turns it on: the tool is opt-in per the Phase 6 plan, and
# the A/B toggles it.
sub code_index_enabled {
	my $v = eval { &setting_grabber({ app => 'mail', setting => 'coding_semantic' }) };
	return 0 unless defined $v && length $v;
	$v =~ s/^\s+|\s+$//g;
	return $v =~ /^(?:1|on|yes|true)$/i ? 1 : 0;
}

sub code_index_text_hash {
	my ($text) = @_;
	return sha256_hex(defined $text ? $text : '');
}

# --- chunking ---------------------------------------------------------------
# One chunk per top-level Perl sub / JS function: a header, the doc comment, and
# the body, capped. Pure: a path and its text in, chunk hashes out.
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
		my $chunk = join "\n",
			("$path:" . ($i + 1) . '-' . ($end + 1) . " $kind $name"), @doc, $body;
		$chunk = substr($chunk, 0, $CODE_INDEX_MAX_CHARS);
		my $base = "$path#$name";
		my $id = $seen{$base}++ ? $base . ':' . ($i + 1) : $base;
		push @out, {
			id    => $id,
			path  => $path,
			name  => $name,
			kind  => $kind,
			start => $i + 1,
			end   => $end + 1,
			text  => $chunk,
		};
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
	my @chunks;
	foreach my $file ( sort @files ) {
		my $rel = $file;
		$rel =~ s{^\Q$repo\E/+}{};
		my $text = eval { File::Slurp::read_file($file) } // '';
		push @chunks, @{ &code_index_chunk_file($rel, $text) };
	}
	return \@chunks;
}

sub _code_index_git_head {
	my ($repo) = @_;
	return '' unless defined $repo && length $repo;
	my $out = '';
	if (open(my $fh, '-|', 'git', '-C', $repo, 'rev-parse', 'HEAD')) {
		local $/;
		$out = <$fh> // '';
		close $fh;
	}
	$out =~ s/\s+//g;
	return $out;
}

sub _code_index_db {
	my ($path, $create) = @_;
	require DBI;
	my $dbh = DBI->connect("dbi:SQLite:dbname=$path", '', '', {
		RaiseError => 0, PrintError => 0, ReadOnly => ($create ? 0 : 1),
	});
	return undef unless $dbh;
	if ($create) {
		$dbh->do('create table if not exists chunk (id text primary key, path text, name text, kind text, start int, "end" int, text_hash text, dim int, vector blob)');
		$dbh->do('create table if not exists meta (k text primary key, v text)');
	}
	return $dbh;
}

# Build or refresh the index. An unchanged chunk (same id and text hash) keeps
# its vector; only the delta is embedded.
sub code_index_build {
	my ($opts) = @_;
	$opts = {} unless ref $opts eq 'HASH';
	my $repo = defined $opts->{'repo'} && length $opts->{'repo'} ? $opts->{'repo'} : &coding_repo();
	my $model = $opts->{'model'} // &code_index_model();
	my $path = $opts->{'path'} // &code_index_path();
	my $started = time;
	my $chunks = &code_index_chunks($repo, $opts->{'paths'});
	return { ok => 0, error => 'no chunks to index' } unless ref $chunks eq 'ARRAY' && @$chunks;
	my $dbh = &_code_index_db($path, 1);
	return { ok => 0, error => 'could not open the index database' } unless $dbh;

	my %existing;
	my $rows = $dbh->selectall_arrayref('select id, text_hash, dim, vector from chunk', { Slice => {} });
	foreach my $row ( @{ $rows || [] } ) {
		$existing{ $row->{'id'} } = $row if defined $row->{'vector'} && length $row->{'vector'};
	}

	my (@need, @texts);
	for my $i ( 0 .. $#$chunks ) {
		my $hash = &code_index_text_hash($chunks->[$i]{'text'});
		$chunks->[$i]{'hash'} = $hash;
		my $old = $existing{ $chunks->[$i]{'id'} };
		if ($old && ($old->{'text_hash'} // '') eq $hash) {
			$chunks->[$i]{'vector'} = $old->{'vector'};
			$chunks->[$i]{'dim'} = $old->{'dim'};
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
			my $last = $i + $batch - 1 < $#texts ? $i + $batch - 1 : $#texts;
			my @slice = @texts[$i .. $last];
			my $emb = &_semantic_embed(\@slice, $model, {
				batch => scalar @slice, request_timeout => 300, connect_timeout => 8,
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
		}
	}

	$dbh->begin_work;
	$dbh->do('delete from chunk');
	my $ins = $dbh->prepare('insert or replace into chunk (id, path, name, kind, start, "end", text_hash, dim, vector) values (?,?,?,?,?,?,?,?,?)');
	my $n = 0;
	foreach my $c ( @$chunks ) {
		my $vec = $c->{'vector'};
		next unless defined $vec && length $vec;
		$ins->execute($c->{'id'}, $c->{'path'}, $c->{'name'}, $c->{'kind'}, $c->{'start'}, $c->{'end'}, $c->{'hash'}, $c->{'dim'} // 0, $vec);
		$n++;
	}
	my $commit = (defined $opts->{'indexed_commit'} && length $opts->{'indexed_commit'})
		? $opts->{'indexed_commit'} : &_code_index_git_head($repo);
	my %meta = (
		model => $model, count => $n, dim => $dim, repo => $repo,
		indexed_commit => $commit, built_at => &rightNow(),
	);
	foreach my $k ( sort keys %meta ) {
		$dbh->do('insert or replace into meta (k,v) values (?,?)', undef, $k, $meta{$k});
	}
	$dbh->commit;
	$dbh->disconnect;
	return { ok => 1, path => $path, model => $model, count => $n,
		embedded => scalar @need, dim => $dim, seconds => time - $started,
		indexed_commit => $commit };
}

sub code_index_query {
	my ($text, $opts) = @_;
	$opts = {} unless ref $opts eq 'HASH';
	$text = '' unless defined $text;
	$text =~ s/^\s+|\s+$//g;
	return { ok => 0, error => 'no query' } unless length $text;
	my $path = $opts->{'path'} // &code_index_path();
	my $dbh = &_code_index_db($path, 0);
	return { ok => 0, error => 'the code index is not built' } unless $dbh;
	my $meta = $dbh->selectall_arrayref('select k, v from meta', { Slice => {} }) || [];
	my %m = map { $_->{'k'} => $_->{'v'} } @{$meta};
	my $model = $m{'model'} // &code_index_model();
	my $limit = int($opts->{'limit'} // $CODE_INDEX_LIMIT);
	$limit = 1 if $limit < 1;
	$limit = 20 if $limit > 20;
	my $rows = $dbh->selectall_arrayref('select id, path, name, kind, start, "end", dim, vector from chunk', { Slice => {} }) || [];
	$dbh->disconnect;
	return { ok => 0, error => 'the code index is empty' } unless @$rows;
	my $emb = &_semantic_embed([$text], $model, { batch => 1, request_timeout => 30, connect_timeout => 8 });
	return { ok => 0, error => ($emb->{'error'} // 'the embedding call failed') }
		unless ref $emb eq 'HASH' && $emb->{'ok'};
	my @query = map { 0 + $_ } @{ $emb->{'embeddings'}[0] || [] };
	return { ok => 0, error => 'the query embedding is empty' } unless @query;
	&_semantic_normalize(\@query);
	my @scored;
	foreach my $row ( @$rows ) {
		my @vec = unpack('f*', $row->{'vector'} // '');
		next unless @vec && @vec == @query;
		my $dot = 0;
		$dot += $vec[$_] * $query[$_] for 0 .. $#query;
		push @scored, {
			id => $row->{'id'}, path => $row->{'path'}, name => $row->{'name'},
			kind => $row->{'kind'}, start => $row->{'start'}, end => $row->{'end'},
			score => $dot,
		};
	}
	@scored = sort { $b->{'score'} <=> $a->{'score'} || $a->{'id'} cmp $b->{'id'} } @scored;
	@scored = @scored[0 .. $limit - 1] if @scored > $limit;
	return { ok => 1, model => $model, dim => scalar @query, matches => \@scored };
}

# The top hunks for a task, as a block for the system prompt: the agent does not
# have to choose a search tool, and the code is in context from the first turn.
# Reads the range from the repo so the block is the code as it stands. Never
# dies; an empty string means no block.
sub code_index_context {
	my ($text, $opts) = @_;
	$opts = {} unless ref $opts eq 'HASH';
	return '' unless defined $text && length $text;
	return '' unless &code_index_enabled();
	my $repo = (defined $opts->{'repo'} && length $opts->{'repo'}) ? $opts->{'repo'} : &coding_repo();
	my $found = eval { &code_index_query($text, { limit => ($opts->{'limit'} // 4) }) };
	return '' unless ref $found eq 'HASH' && $found->{'ok'};
	my $rows = $found->{'matches'};
	return '' unless ref $rows eq 'ARRAY' && @$rows;
	my $max_chars = int($opts->{'max_chars'} // 1200);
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
		$range = substr($range, 0, $max_chars) . "\n... [trimmed]" if length $range > $max_chars;
		push @out, $path . ':' . $start . '-' . $end . ' ' . ($row->{'name'} // '') . "\n" . $range;
	}
	return '' unless @out;
	return "Likely code for this task (from the code index; read the range before you change it):\n"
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
	$dbh->disconnect;
	return { ok => 1, path => $path, %m, chunks => ($count + 0) };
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

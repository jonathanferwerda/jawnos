#!/usr/bin/perl
# jawnql slice 11 (job 00001035): import the machine-local memory, code and
# semantic indexes into the jawnql-service `retrieval_index` collection.
#
# Reads (never writes) the three derived local indexes:
#   run/memory_index.db    MemoryIndex.pm chunk rows (notes, appointment notes)
#   run/code_index.db      CodeIndex.pm chunk rows (source, jobs, messages)
#   run/semantic_index.json Semantic.pm documents (help/action/learned)
# and emits one deterministic retrieval_index JSONL row per document (keys
# sorted: action_kind, app, index, kind, pointer, text, title, ts, uuid,
# [vector], visibility; storage key `index:pointer`), matching
# engine/crates/jawnql-service/src/retrieval.rs RetrievalDoc::to_json_line.
#
# Modes:
#   --dry-run            read and report (no files, no socket)
#   --write              write retrieval_index.jsonl + retrieval_manifest.json
#                        under --out (default run/retrieval-import)
#   --verify             regenerate rows and compare with the written rows and
#                        the manifest (row count, sha256, per-index counts and
#                        source freshness watermarks); exit 1 on any mismatch
#   --socket PATH        push every row to a running jawnqld via the batched
#                        Opcode::Retrieval import op (op 2, rows packed per
#                        durable page so one page holds many rows); combine
#                        with --write to also write the local files
#   --json               machine-readable summary on stdout
#
# The source index DBs and the live house database are never altered: SQLite
# is opened read-only with `PRAGMA query_only = ON`. Watermarks (memory built_at
# + count, code indexed_commit + built_at, semantic built_at + source_hash,
# source file sizes/mtimes) are recorded in retrieval_manifest.json so a later
# --verify reports a stale import by index name.

use strict;
use warnings;
use utf8;

use FindBin;
use lib "$FindBin::Bin/../lib";

use Digest::SHA qw(sha256_hex);
use Encode ();
use File::Path qw(make_path);
use File::Spec ();
use Getopt::Long qw(GetOptions);
use JSON::PP ();

binmode(STDOUT, ':raw');
binmode(STDERR, ':raw');

my $COLLECTION = 'retrieval_index';
my $ROWS_FILE = 'retrieval_index.jsonl';
my $MANIFEST_FILE = 'retrieval_manifest.json';

my ($root, $memory_path, $code_path, $semantic_path, $out_dir, $socket);
my ($dry_run, $write, $verify, $json_out, $help);
my ($leaf_window_ms, $leaf_now);
my @leaf_pins;
GetOptions(
	'root=s'      => \$root,
	'memory=s'    => \$memory_path,
	'code=s'      => \$code_path,
	'semantic=s'  => \$semantic_path,
	'out=s'       => \$out_dir,
	'socket=s'    => \$socket,
	'leaf-window-ms=i' => \$leaf_window_ms,
	'leaf-now=i'       => \$leaf_now,
	'leaf-pin=s@'      => \@leaf_pins,
	'dry-run'     => \$dry_run,
	'write'       => \$write,
	'verify'      => \$verify,
	'json'        => \$json_out,
	'help|h'      => \$help,
) or usage(2);
usage(0) if $help;
usage(2) if $verify && ($dry_run || $write || defined $socket);
usage(2) if !$verify && !$dry_run && !$write && !defined $socket;

$root = File::Spec->rel2abs(defined $root && length $root ? $root : "$FindBin::Bin/..");
$memory_path = "$root/run/memory_index.db" unless defined $memory_path && length $memory_path;
$code_path = "$root/run/code_index.db" unless defined $code_path && length $code_path;
$semantic_path = "$root/run/semantic_index.json" unless defined $semantic_path && length $semantic_path;
$out_dir = "$root/run/retrieval-import" unless defined $out_dir && length $out_dir;

my $json = JSON::PP->new->canonical(1)->utf8(1);
my $json_pretty = JSON::PP->new->canonical(1)->pretty(1)->utf8(1);

sub usage {
	my ($code) = @_;
	my $text = <<'USAGE';
usage: jawnql_import_retrieval.pl [options]

  --root DIR        repository root (default: parent of scripts/)
  --memory PATH     memory index SQLite file (default run/memory_index.db)
  --code PATH       code index SQLite file (default run/code_index.db)
  --semantic PATH   semantic index JSON file (default run/semantic_index.json)
  --out DIR         output directory for rows + manifest (default run/retrieval-import)
  --dry-run         read and report only (no files written, no socket push)
  --write           write retrieval_index.jsonl and retrieval_manifest.json
  --verify          regenerate rows and verify the written rows + manifest
  --socket PATH     push rows to a running jawnqld (packed retrieval import)
  --leaf-window-ms MS  leaf mode: keep only rows with a record time inside the
                    recent window ([now - MS, now]) plus --leaf-pin rows; static
                    code/semantic docs (ts=0) are left to the hub deep lookup
  --leaf-now MS     leaf window's current epoch ms (default now)
  --leaf-pin KEY    keep one `index:pointer` row in leaf mode (repeatable)
  --json            print a machine-readable summary on stdout
  --help            this help
USAGE
	print $code ? STDERR $text : STDOUT $text;
	exit $code;
}

sub fail {
	my ($msg) = @_;
	$msg = '' unless defined $msg;
	$msg =~ s/\s+$//;
	print STDERR "jawnql_import_retrieval: $msg\n";
	exit 1;
}

sub str16 {
	my ($text) = @_;
	$text = '' unless defined $text;
	my $bytes = utf8::is_utf8($text) ? Encode::encode('UTF-8', $text) : $text;
	die "name too long for body\n" if length($bytes) > 0xFFFF;
	return pack('v', length $bytes) . $bytes;
}

sub stat_token {
	my ($path) = @_;
	my @st = stat($path);
	return undef unless @st;
	return { size => 0 + $st[7], mtime => 0 + $st[9] };
}

sub open_sqlite_ro {
	my ($path, $what) = @_;
	require DBI;
	my $dbh = eval {
		DBI->connect(
			"dbi:SQLite:dbname=$path", '', '',
			{ RaiseError => 0, PrintError => 0, ReadOnly => 1, sqlite_unicode => 1 },
		);
	};
	fail("cannot open $what index $path: " . ($@ || DBI->errstr || 'unknown error'))
		unless $dbh;
	eval { $dbh->do('PRAGMA query_only = ON') };
	return $dbh;
}

sub sqlite_meta {
	my ($dbh) = @_;
	my $rows = eval {
		$dbh->selectall_arrayref('select k, v from meta', { Slice => {} })
	} || [];
	my %meta;
	foreach my $row (@$rows) {
		next unless ref $row eq 'HASH';
		my $k = $row->{'k'} // '';
		next unless length $k;
		$meta{$k} = defined $row->{'v'} ? "$row->{'v'}" : '';
	}
	return \%meta;
}

sub num_or_zero {
	my ($value) = @_;
	return 0 unless defined $value && !ref $value && "$value" =~ /^-?\d+$/;
	return 0 + "$value";
}

sub clean_text {
	my ($text, $cap) = @_;
	$text = '' unless defined $text && !ref $text;
	$text = "$text";
	$text =~ s/\r\n?/\n/g;
	$text =~ s/^\s+|\s+$//g;
	$cap = 4000 unless defined $cap;
	$text = substr($text, 0, $cap) if length($text) > $cap;
	return $text;
}

sub doc_row {
	my ($doc) = @_;
	my %out = (
		action_kind => defined $doc->{'action_kind'} ? "$doc->{'action_kind'}" : '',
		app         => defined $doc->{'app'} ? "$doc->{'app'}" : '',
		index       => defined $doc->{'index'} ? "$doc->{'index'}" : '',
		kind        => defined $doc->{'kind'} ? "$doc->{'kind'}" : '',
		pointer     => defined $doc->{'pointer'} ? "$doc->{'pointer'}" : '',
		text        => defined $doc->{'text'} ? "$doc->{'text'}" : '',
		title       => defined $doc->{'title'} ? "$doc->{'title'}" : '',
		ts          => num_or_zero($doc->{'ts'}),
		uuid        => defined $doc->{'uuid'} ? "$doc->{'uuid'}" : '',
		visibility  => (defined $doc->{'visibility'} && length "$doc->{'visibility'}")
			? "$doc->{'visibility'}" : 'house',
	);
	if (ref $doc->{'vector'} eq 'ARRAY' && @{ $doc->{'vector'} }) {
		my @vec = map { 0 + $_ } grep {
			defined $_ && !ref $_ && $_ =~ /^-?(?:\d+\.?\d*|\.\d+)(?:[eE][-+]?\d+)?$/
		} @{ $doc->{'vector'} };
		$out{'vector'} = \@vec if @vec;
	}
	return \%out;
}

sub line_for {
	my ($doc) = @_;
	return $json->encode(doc_row($doc));
}

sub read_memory_index {
	my ($path) = @_;
	my $info = {
		path => $path, present => (-f $path ? 1 : 0), rows => 0,
		file => (-f $path ? stat_token($path) : undef),
		watermark => {},
	};
	return ([], $info) unless $info->{present};
	my $dbh = open_sqlite_ro($path, 'memory');
	my $meta = sqlite_meta($dbh);
	my $raw = eval { $dbh->selectall_arrayref('select * from chunk', { Slice => {} }) } || [];
	eval { $dbh->disconnect };
	my %groups;
	foreach my $row (@$raw) {
		next unless ref $row eq 'HASH';
		my $uuid = defined $row->{'uuid'} ? "$row->{'uuid'}" : '';
		next unless length $uuid;
		my $source = defined $row->{'source'} && length "$row->{'source'}"
			? "$row->{'source'}" : 'note';
		my $key = "$source:$uuid";
		my $g = $groups{$key} ||= {
			source => $source, uuid => $uuid, app => '', ts => 0,
			title => '', chunks => [],
		};
		$g->{'app'} = "$row->{'app'}" if !length $g->{'app'}
			&& defined $row->{'app'} && length "$row->{'app'}";
		my $ts = num_or_zero($row->{'ts'});
		$g->{'ts'} = $ts if $ts > $g->{'ts'};
		$g->{'title'} = clean_text($row->{'title'}, 300) if !length $g->{'title'}
			&& defined $row->{'title'} && length "$row->{'title'}";
		my $excerpt = clean_text($row->{'excerpt'}, 4000);
		my $words = clean_text($row->{'words'}, 4000);
		my $part = length $excerpt ? $excerpt : $words;
		push @{ $g->{'chunks'} }, [ num_or_zero($row->{'seq'}), $part ] if length $part;
	}
	my @docs;
	foreach my $key (sort keys %groups) {
		my $g = $groups{$key};
		next unless $g->{'uuid'} =~ /\S/;
		my @parts = map { $_->[1] } sort { $a->[0] <=> $b->[0] } @{ $g->{'chunks'} };
		my $text = clean_text(join(' ', @parts), 4000);
		$text = $g->{'title'} unless length $text;
		my $source = $g->{'source'};
		push @docs, {
			index => 'memory', pointer => "$source:$g->{'uuid'}",
			uuid => $g->{'uuid'}, app => $g->{'app'}, kind => $source,
			action_kind => '', ts => $g->{'ts'}, title => $g->{'title'},
			text => $text, visibility => 'house',
		};
	}
	my $count = scalar @docs;
	my $built = num_or_zero($meta->{'built_at'});
	my $source_watermark = $meta->{'source_watermark'} // $meta->{'watermark'} // '';
	$info->{rows} = $count;
	$info->{watermark} = {
		built_at => $built,
		count => $count,
		source_watermark => "$source_watermark",
		model => $meta->{'model'} // '',
		backend => $meta->{'backend'} // '',
	};
	return (\@docs, $info);
}

sub read_code_index {
	my ($path) = @_;
	my $info = {
		path => $path, present => (-f $path ? 1 : 0), rows => 0,
		file => (-f $path ? stat_token($path) : undef),
		watermark => {},
	};
	return ([], $info) unless $info->{present};
	my $dbh = open_sqlite_ro($path, 'code');
	my $meta = sqlite_meta($dbh);
	my $raw = eval { $dbh->selectall_arrayref('select * from chunk', { Slice => {} }) } || [];
	eval { $dbh->disconnect };
	my %by_pointer;
	foreach my $row (@$raw) {
		next unless ref $row eq 'HASH';
		my $path_col = defined $row->{'path'} ? "$row->{'path'}" : '';
		my $kind = defined $row->{'kind'} && length "$row->{'kind'}" ? "$row->{'kind'}" : 'source';
		my $name = defined $row->{'name'} ? "$row->{'name'}" : '';
		my $id = defined $row->{'id'} ? "$row->{'id'}" : '';
		my ($pointer, $uuid);
		if ($path_col =~ /^(job|message):(.+)$/) {
			$pointer = $path_col;
			$uuid = $2;
			$kind = $1 if $kind eq 'source' || !length $kind;
			$name = $uuid unless length $name;
		}
		else {
			my $start = num_or_zero($row->{'start'});
			my $end = num_or_zero($row->{'end'});
			next unless length $path_col;
			$pointer = "$path_col:$start-$end";
			$uuid = length $id ? $id : $pointer;
		}
		my $words = clean_text($row->{'words'}, 4000);
		my $text = length $words ? $words : $name;
		$by_pointer{$pointer} = {
			index => 'code', pointer => $pointer, uuid => $uuid,
			app => '', kind => $kind, action_kind => '', ts => 0,
			title => $name, text => $text, visibility => 'house',
		};
	}
	my @docs = map { $by_pointer{$_} } sort keys %by_pointer;
	$info->{rows} = scalar @docs;
	$info->{watermark} = {
		indexed_commit => $meta->{'indexed_commit'} // '',
		built_at => num_or_zero($meta->{'built_at'}),
		indexed_at => $meta->{'indexed_at'} // '',
		model => $meta->{'model'} // '',
		dim => num_or_zero($meta->{'dim'}),
	};
	return (\@docs, $info);
}

sub read_semantic_index {
	my ($path) = @_;
	my $info = {
		path => $path, present => (-f $path ? 1 : 0), rows => 0,
		file => (-f $path ? stat_token($path) : undef),
		watermark => {},
	};
	return ([], $info) unless $info->{present};
	open my $fh, '<:raw', $path or fail("cannot read semantic index $path: $!");
	local $/;
	my $raw = <$fh>;
	close $fh;
	my $data = eval { JSON::PP->new->utf8(1)->decode($raw // '') };
	fail("semantic index $path is not valid JSON: $@") unless ref $data eq 'HASH';
	my $docs = ref $data->{'docs'} eq 'ARRAY' ? $data->{'docs'} : [];
	my @rows;
	my %seen;
	foreach my $row (@$docs) {
		next unless ref $row eq 'HASH';
		my $id = defined $row->{'id'} ? "$row->{'id'}" : '';
		next unless length $id;
		next if $seen{$id}++;
		my $title = clean_text($row->{'title'}, 300);
		my $app = defined $row->{'app'} ? "$row->{'app'}" : '';
		my $kind = defined $row->{'kind'} && length "$row->{'kind'}" ? "$row->{'kind'}" : 'doc';
		my $action_kind = defined $row->{'action_kind'} ? "$row->{'action_kind'}" : '';
		my $text = '';
		if (defined $row->{'text'} && !ref $row->{'text'} && length "$row->{'text'}") {
			$text = clean_text($row->{'text'}, 4000);
		}
		if (!length $text) {
			my @parts = ($title, $app, $row->{'action'} // '', $kind);
			foreach my $list ($row->{'head_words'}, $row->{'body_words'}) {
				push @parts, map { "$_" } grep { defined $_ && !ref $_ }
					@{ ref $list eq 'ARRAY' ? $list : [] };
			}
			$text = clean_text(join(' ', grep { length } @parts), 4000);
		}
		$text = $id unless length $text;
		my $doc = {
			index => 'semantic', pointer => $id, uuid => $id, app => $app,
			kind => $kind, action_kind => $action_kind, ts => 0,
			title => $title, text => $text, visibility => 'house',
		};
		if (ref $row->{'vector'} eq 'ARRAY' && @{ $row->{'vector'} }) {
			my @vec = map { 0 + $_ } grep { defined $_ && !ref $_ } @{ $row->{'vector'} };
			$doc->{'vector'} = \@vec if @vec;
		}
		push @rows, $doc;
	}
	@rows = sort { $a->{'pointer'} cmp $b->{'pointer'} } @rows;
	$info->{rows} = scalar @rows;
	$info->{watermark} = {
		built_at => num_or_zero($data->{'built_at'}),
		source_hash => $data->{'source_hash'} // '',
		backend => $data->{'backend'} // '',
		model => $data->{'model'} // '',
		dim => num_or_zero($data->{'dim'}),
		version => num_or_zero($data->{'version'}),
	};
	return (\@rows, $info);
}

my ($memory_docs, $memory_info) = read_memory_index($memory_path);
my ($code_docs, $code_info) = read_code_index($code_path);
my ($semantic_docs, $semantic_info) = read_semantic_index($semantic_path);

my %info = (memory => $memory_info, code => $code_info, semantic => $semantic_info);
my %docs_by_index = (memory => $memory_docs, code => $code_docs, semantic => $semantic_docs);
my %leaf_pin = map { $_ => 1 } @leaf_pins;
my $leaf_cutoff;
if (defined $leaf_window_ms && $leaf_window_ms >= 0) {
	my $now = defined $leaf_now ? $leaf_now : int(time() * 1000);
	$leaf_cutoff = $now - $leaf_window_ms;
}
my @all_docs;
my @all_lines;
my %index_stats;
foreach my $name (qw(memory code semantic)) {
	my $docs = $docs_by_index{$name};
	my $dropped = 0;
	if (defined $leaf_cutoff) {
		my @kept;
		foreach my $doc (@$docs) {
			my $key = "$doc->{'index'}:$doc->{'pointer'}";
			my $ts = defined $doc->{'ts'} && "$doc->{'ts'}" =~ /^-?\d+$/ ? 0 + $doc->{'ts'} : 0;
			if ($leaf_pin{$key} || ($ts > 0 && $ts >= $leaf_cutoff)) {
				push @kept, $doc;
			} else {
				$dropped++;
			}
		}
		$docs = \@kept;
	}
	my @lines = map { line_for($_) } @$docs;
	push @all_docs, map { [ $docs->[$_], $lines[$_] ] } 0 .. $#lines;
	push @all_lines, @lines;
	$index_stats{$name} = {
		present => $info{$name}{present} ? 1 : 0,
		rows => scalar @lines,
		sha256 => sha256_hex(join("\n", @lines) . (@lines ? "\n" : '')),
		path => $info{$name}{path},
		file => $info{$name}{file},
		watermark => $info{$name}{watermark},
		leaf_dropped => $dropped,
	};
}

my $rows_bytes = join("\n", @all_lines) . (@all_lines ? "\n" : '');
my $rows_sha = sha256_hex($rows_bytes);
my %freshness;
foreach my $name (qw(memory code semantic)) {
	$freshness{$name} = {
		present => $info{$name}{present},
		file => $info{$name}{file},
		watermark => $info{$name}{watermark},
	};
}

my %summary = (
	ok => 1,
	collection => $COLLECTION,
	root => $root,
	out => $out_dir,
	total_rows => scalar @all_lines,
	rows_sha256 => $rows_sha,
	(defined $leaf_cutoff ? (
		leaf => {
			window_ms => 0 + $leaf_window_ms,
			cutoff_ms => 0 + $leaf_cutoff,
			pins => scalar keys %leaf_pin,
			dropped => { map { $_ => $index_stats{$_}{leaf_dropped} } qw(memory code semantic) },
		},
	) : ()),
	indexes => {
		memory => {
			present => $info{memory}{present}, rows => $index_stats{memory}{rows},
			sha256 => $index_stats{memory}{sha256},
			watermark => $info{memory}{watermark},
		},
		code => {
			present => $info{code}{present}, rows => $index_stats{code}{rows},
			sha256 => $index_stats{code}{sha256},
			watermark => $info{code}{watermark},
		},
		semantic => {
			present => $info{semantic}{present}, rows => $index_stats{semantic}{rows},
			sha256 => $index_stats{semantic}{sha256},
			watermark => $info{semantic}{watermark},
		},
	},
);

if ($verify) {
	my @problems;
	my $rows_path = "$out_dir/$ROWS_FILE";
	my $manifest_path = "$out_dir/$MANIFEST_FILE";
	my ($manifest, $saved_rows);
	if (!-f $manifest_path) {
		push @problems, "manifest missing: $manifest_path";
	}
	else {
		open my $mfh, '<:raw', $manifest_path or fail("cannot read $manifest_path: $!");
		local $/;
		my $raw = <$mfh>;
		close $mfh;
		$manifest = eval { JSON::PP->new->utf8(1)->decode($raw // '') };
		push @problems, "manifest is not valid JSON: $@" unless ref $manifest eq 'HASH';
	}
	if (!-f $rows_path) {
		push @problems, "rows file missing: $rows_path";
	}
	else {
		open my $rfh, '<:raw', $rows_path or fail("cannot read $rows_path: $!");
		local $/;
		$saved_rows = <$rfh>;
		close $rfh;
		push @problems, "rows file differs from the current indexes"
			unless (defined $saved_rows ? $saved_rows : '') eq $rows_bytes;
	}
	if (ref $manifest eq 'HASH') {
		my $want_sha = $manifest->{'rows_sha256'} // $manifest->{'sha256'} // '';
		push @problems, "rows sha256 mismatch (manifest $want_sha, current $rows_sha)"
			if $want_sha ne $rows_sha;
		my $m_rows = $manifest->{'total_rows'} // $manifest->{'rows'};
		push @problems, "row count mismatch (manifest " . ($m_rows // '?')
			. ", current " . scalar(@all_lines) . ")"
			if defined $m_rows && $m_rows != scalar(@all_lines);
		my $m_idx = ref $manifest->{'indexes'} eq 'HASH' ? $manifest->{'indexes'} : {};
		my $m_fresh = ref $manifest->{'freshness'} eq 'HASH' ? $manifest->{'freshness'} : {};
		foreach my $name (qw(memory code semantic)) {
			my $want = $index_stats{$name};
			my $got = ref $m_idx->{$name} eq 'HASH' ? $m_idx->{$name} : {};
			push @problems, "$name row count mismatch (manifest " . ($got->{'rows'} // '?')
				. ", current $want->{rows})"
				if ($got->{'rows'} // -1) != $want->{rows};
			push @problems, "$name row sha256 mismatch"
				if ($got->{'sha256'} // '') ne $want->{sha256};
			my $mf = ref $m_fresh->{$name} eq 'HASH' ? $m_fresh->{$name} : {};
			if (($mf->{'present'} // -1) != $info{$name}{present}) {
				push @problems, "$name index presence changed since import";
				next;
			}
			my $oldw = ref $mf->{'watermark'} eq 'HASH' ? $mf->{'watermark'} : {};
			my $neww = $info{$name}{watermark};
			my $changed = 0;
			foreach my $k (sort keys %$neww) {
				$changed = 1 if ($oldw->{$k} // '') ne ($neww->{$k} // '');
			}
			push @problems, "$name index source watermark changed since import (stale)"
				if $changed;
			my $oldf = ref $mf->{'file'} eq 'HASH' ? $mf->{'file'} : {};
			my $newf = $info{$name}{file} || {};
			if (($oldf->{'size'} // -1) != ($newf->{'size'} // -1)
				|| ($oldf->{'mtime'} // -1) != ($newf->{'mtime'} // -1)) {
				push @problems, "$name index file changed since import (stale)";
			}
		}
	}
	$summary{'mode'} = 'verify';
	$summary{'verify'} = { ok => (@problems ? 0 : 1), problems => \@problems };
	$summary{'ok'} = @problems ? 0 : 1;
	if ($json_out) {
		print $json->encode(\%summary);
	}
	else {
		print "verify: ", (@problems ? 'FAIL' : 'ok'),
			" (rows=" . scalar(@all_lines) . " sha256=$rows_sha)\n";
		print "  problem: $_\n" for @problems;
	}
	exit(@problems ? 1 : 0);
}

my @wrote;
if ($write && !$dry_run) {
	make_path($out_dir);
	my $rows_path = "$out_dir/$ROWS_FILE";
	my $manifest_path = "$out_dir/$MANIFEST_FILE";
	my $manifest = {
		version => 1,
		collection => $COLLECTION,
		key_format => 'index:pointer',
		generated_at => int(time() * 1000),
		total_rows => scalar @all_lines,
		rows_sha256 => $rows_sha,
		rows_file => $ROWS_FILE,
		manifest_file => $MANIFEST_FILE,
		indexes => {
			memory => {
				present => $info{memory}{present},
				rows => $index_stats{memory}{rows},
				sha256 => $index_stats{memory}{sha256},
				path => $memory_path,
				watermark => $info{memory}{watermark},
			},
			code => {
				present => $info{code}{present},
				rows => $index_stats{code}{rows},
				sha256 => $index_stats{code}{sha256},
				path => $code_path,
				watermark => $info{code}{watermark},
			},
			semantic => {
				present => $info{semantic}{present},
				rows => $index_stats{semantic}{rows},
				sha256 => $index_stats{semantic}{sha256},
				path => $semantic_path,
				watermark => $info{semantic}{watermark},
			},
		},
		freshness => \%freshness,
	};
	my $tmp_rows = "$rows_path.tmp.$$";
	open my $rfh, '>:raw', $tmp_rows or fail("cannot write $tmp_rows: $!");
	print $rfh $rows_bytes;
	close $rfh or fail("cannot close $tmp_rows: $!");
	rename($tmp_rows, $rows_path) or fail("cannot rename $tmp_rows to $rows_path: $!");
	my $tmp_manifest = "$manifest_path.tmp.$$";
	open my $mfh, '>:raw', $tmp_manifest or fail("cannot write $tmp_manifest: $!");
	print $mfh $json_pretty->encode($manifest);
	close $mfh or fail("cannot close $tmp_manifest: $!");
	rename($tmp_manifest, $manifest_path)
		or fail("cannot rename $tmp_manifest to $manifest_path: $!");
	push @wrote, $rows_path, $manifest_path;
}
$summary{'wrote'} = \@wrote if @wrote;

my $IMPORT_BATCH_ROWS = 256;
my $IMPORT_BATCH_BYTES = 256 * 1024;
my $pushed = 0;
my $pushed_pages = 0;
if (defined $socket && length $socket && !$dry_run) {
	require DBI;
	require DBD::JawnQL;
	my $sock = eval { DBD::JawnQL::dr::_open_socket({ socket => $socket }) };
	fail("cannot connect to jawnqld at $socket: " . ($@ || 'unknown error')) unless $sock;
	my $priv = { sock => $sock, next_id => 1 };
	my $ok = eval {
		my ($sid, $tok) = DBD::JawnQL::_hello_on($priv, 'jawnql-import-retrieval');
		my $sid_ok = $sid;
		$priv->{session_id} = $sid_ok;
		$priv->{token} = $tok;
		my @batch;
		my $batch_bytes = 0;
		my $flush = sub {
			return unless @batch;
			my $body = DBD::JawnQL::_encode_retrieval_import(\@batch);
			my $reply = DBD::JawnQL::_authenticated_request_on(
				$priv, DBD::JawnQL::OP_RETRIEVAL(), $body);
			my $res = DBD::JawnQL::_decode_retrieval_import_reply($reply);
			$pushed += $res->{'imported'};
			$pushed_pages += $res->{'pages'};
			@batch = ();
			$batch_bytes = 0;
		};
		for my $line (@all_lines) {
			my $value = utf8::is_utf8($line) ? Encode::encode('UTF-8', $line) : $line;
			push @batch, $value;
			$batch_bytes += length $value;
			$flush->() if @batch >= $IMPORT_BATCH_ROWS || $batch_bytes >= $IMPORT_BATCH_BYTES;
		}
		$flush->();
		eval { DBD::JawnQL::_authenticated_request_on($priv, DBD::JawnQL::OP_BYE(), '') };
		$sock->close;
		1;
	};
	if (!$ok) {
		my $err = $@ || 'unknown error';
		$err =~ s/\s+$//;
		fail("socket push failed after $pushed row(s): $err");
	}
}
$summary{'pushed'} = $pushed if defined $socket && length $socket && !$dry_run;
$summary{'pages'} = $pushed_pages if defined $socket && length $socket && !$dry_run;

$summary{'mode'} = $dry_run ? 'dry-run'
	: ($write && defined $socket ? 'write+socket' : ($write ? 'write' : 'socket'));
$summary{'dry_run'} = 1 if $dry_run;

if ($json_out) {
	print $json->encode(\%summary);
}
else {
	foreach my $name (qw(memory code semantic)) {
		my $s = $summary{indexes}{$name};
		print "$name: present=$s->{present} rows=$s->{rows} sha256=$s->{sha256}\n";
	}
	print "total: rows=" . scalar(@all_lines) . " sha256=$rows_sha\n";
	print "wrote: $_\n" for @wrote;
	print "pushed: $pushed row(s) to $socket\n" if defined $socket && length $socket && !$dry_run;
	print "dry-run: nothing written or pushed\n" if $dry_run;
}
exit 0;

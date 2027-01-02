#!/usr/bin/perl
# jawnql_import_sqlite.pl - the SQLite migration importer (jawnql slice 10,
# job 00000710, docs/jawnql.md decisions 10 and 19, roadmap row 17).
#
#   perl scripts/jawnql_import_sqlite.pl --source DATABASE --dest DIR
#   perl scripts/jawnql_import_sqlite.pl --verify --source DATABASE --dest DIR
#   perl scripts/jawnql_import_sqlite.pl --source COPY --dest DIR --batch 500 --json
#
# Import copies the live schema objects and every table's typed rows into a
# self-describing, verified migration bundle:
#
#   DIR/manifest.json      schema, source facts, per-table row count + SHA-256
#                          row hash + file hash, schema hash, normalization
#   DIR/objects.json       every sqlite_master object (table/view/index/trigger)
#   DIR/schema.sql         the object SQL in sqlite_master order
#   DIR/typed_schema.sql   the typed migration target: VARCHAR epoch/duration/
#                          money/real columns retyped to INTEGER/REAL (and
#                          JSON columns to DOCUMENT) per DataCatalog's
#                          native_type, with cast() expression indexes
#                          simplified to plain columns where the retype makes
#                          the cast a no-op (job 00000953). The original
#                          schema.sql is kept beside it for compatibility.
#   DIR/data/<name>.jsonl  one canonical typed row per line, ordered by rowid
#                          (or by primary key column for WITHOUT ROWID tables)
#
# A typed value is `{ "t": "null" }` or `{ "t": "integer"|"real"|"text"|"blob",
# "v": "..." }`: integers and reals are decimal strings (exact 64-bit text and
# deterministic float formatting, non-finite reals spelled `inf`/`-inf`/`nan`
# like the Rust canonical row line), blobs are lowercase hex, text is UTF-8.
# That matches the jawnql typed value model (Null/Int/Float/Text/Bytes) and
# keeps the SQLite storage class each cell actually held, rather than guessing
# from a Perl scalar. An optional public normalizer may be named with
# --normalizer Module::function; it is called per cell and returns the typed
# value hashref (or undef for the default). The concrete catalog normalizer
# `subs::data_catalog_import_normalizer` applies each column's native_type
# mapping (epoch_ms/duration_ms/integer -> integer, money/real/numeric -> real,
# text -> text, blob -> blob); otherwise the storage classes are kept. Every
# manifest column also carries its native_type from data_catalog_normalized_type.
#
# --verify re-reads the source database and recomputes the schema hash and every
# table's row count and row hash, and checks the bundle files' hashes, counts
# and row hashes against the manifest. It exits 0 on exact parity and 1 on any
# mismatch, naming the table and field. This is how parity is proved on a copy
# before any cutover (point --source at the copy).
#
# The bundle is the import input for the jawnql engine (its row importer lands
# with the query/storage cutover). Dual-read shadow comparison, the
# database_engine=jawnql opt-in, the rollback drill and removing SQLite runtime
# dependencies are the remaining parts of job 00000710 and are named in
# docs/jawnql.md.
#
# Exit: 0 ok, 1 verification mismatch, 2 bad arguments or read/write error.

use strict;
use warnings;
binmode(STDOUT, ':encoding(UTF-8)');
binmode(STDERR, ':encoding(UTF-8)');
use utf8;

use Cwd qw(abs_path);
use FindBin;
use lib "$FindBin::Bin/../lib";
# The catalog's normalized native types name each column's typed migration
# target and provide the concrete --normalizer subs::data_catalog_import_normalizer.
require JawnOS::Domain::DataCatalog;
use File::Path qw(make_path);
use File::Spec;
use Getopt::Long qw(GetOptionsFromArray);
use DBI;
use JSON::PP ();
use Digest::SHA ();
use Encode ();

my $IMPORT_SCHEMA = 'jawnql-import-sqlite/1';
my $NORMALIZE_SCHEMA = 'jawnql-import-typed/1';

sub usage {
	print <<'USAGE';
usage: perl scripts/jawnql_import_sqlite.pl [OPTIONS]

  --source PATH        SQLite database to read (default database/jawnos.db)
  --dest DIR           migration bundle directory to write (required)
  --verify             verify SOURCE against an existing --dest bundle
  --batch N            source rows read per query (default 1000)
  --tables a,b         import only these tables (verify then checks them only)
  --normalizer SUB     optional Module::function($table,$column,$declared,
                       $storage,$value) returning a typed value hashref;
                       subs::data_catalog_import_normalizer applies the
                       catalog's native types
  --report FILE        also write the JSON report to FILE
  --json               print the report as JSON on stdout
  --help               print this text

The bundle layout and the typed row encoding are described in the script header.
USAGE
}

sub fail {
	my ($msg, $code) = @_;
	print STDERR "jawnql_import_sqlite: $msg\n";
	exit(defined $code ? $code : 2);
}

sub read_bytes {
	my ($path) = @_;
	open my $fh, '<:raw', $path or fail("cannot read $path: $!");
	local $/;
	my $data = <$fh>;
	close $fh;
	return defined $data ? $data : '';
}

sub write_bytes {
	my ($path, $data) = @_;
	open my $fh, '>:raw', $path or fail("cannot write $path: $!");
	print {$fh} $data or fail("cannot write $path: $!");
	close $fh or fail("close $path: $!");
	return 1;
}

sub json_canon {
	my ($value) = @_;
	return JSON::PP->new->utf8->canonical->encode($value);
}

sub qident {
	my ($name) = @_;
	$name = '' unless defined $name;
	$name =~ s/"/""/g;
	return '"' . $name . '"';
}

sub digest_file {
	my ($path) = @_;
	my $sha = Digest::SHA->new(256);
	$sha->addfile($path, 'b');
	return $sha->hexdigest;
}

sub safe_name {
	my ($table, $used) = @_;
	my $safe = defined $table ? $table : 'table';
	$safe =~ s/[^A-Za-z0-9_.-]/_/g;
	$safe = 'table' unless length $safe;
	$safe = substr($safe, 0, 72) if length($safe) > 72;
	my $base = $safe;
	my $n = 1;
	while ($used->{$safe}) {
		$safe = $base . '_' . $n++;
	}
	$used->{$safe} = 1;
	return $safe;
}

sub open_source {
	my ($path) = @_;
	fail("source database does not exist: $path") unless defined $path && length $path && -f $path;
	my $dbh = eval {
		DBI->connect(
			"dbi:SQLite:dbname=$path", '', '',
			{ RaiseError => 1, PrintError => 0, AutoCommit => 1, sqlite_unicode => 1 },
		);
	};
	fail("cannot open source SQLite database $path: $@") unless $dbh;
	eval { $dbh->do('PRAGMA query_only = ON'); 1 };
	return $dbh;
}

sub read_objects {
	my ($dbh) = @_;
	my $rows = $dbh->selectall_arrayref(
		q{select type, name, tbl_name, sql from sqlite_master
		  where sql is not null and name not like 'sqlite_%'
		  order by type, name},
		{ Slice => {} },
	);
	my @objects;
	for my $row (@{ $rows || [] }) {
		next unless defined $row->{name};
		my $sql = defined $row->{sql} ? $row->{sql} : '';
		push @objects, {
			type       => $row->{type},
			name       => $row->{name},
			tbl_name   => $row->{tbl_name},
			sql        => $sql,
			sql_sha256 => Digest::SHA::sha256_hex($sql),
		};
	}
	return \@objects;
}

sub table_columns {
	my ($dbh, $table) = @_;
	my $rows = $dbh->selectall_arrayref(
		'PRAGMA table_info(' . $dbh->quote($table) . ')', { Slice => {} },
	);
	return [
		map {
			my $declared = defined $_->{type} ? $_->{type} : '';
			{
				name    => $_->{name},
				type    => $declared,
				notnull => 0 + ($_->{notnull} || 0),
				pk      => 0 + ($_->{pk} || 0),
				native_type => &subs::data_catalog_normalized_type($declared, $_->{name}),
			}
		} @{ $rows || [] }
	];
}

sub table_has_rowid {
	my ($dbh, $table) = @_;
	return eval {
		$dbh->selectrow_array('SELECT rowid FROM ' . qident($table) . ' LIMIT 0');
		1;
	} ? 1 : 0;
}

# One canonical typed cell from SQLite's own storage class.
sub typed_cell {
	my ($storage, $value) = @_;
	$storage = 'null' unless defined $storage && length $storage;
	return { t => 'null' } if $storage eq 'null' || !defined $value;
	if ($storage eq 'integer') {
		my $text = "$value";
		$text =~ s/\A\+//;
		$text = '0' if $text eq '-0';
		return { t => 'integer', v => $text };
	}
	if ($storage eq 'real') {
		my $text = sprintf('%.17g', $value + 0);
		# Non-finite REALs use the canonical lowercase spelling `inf`/`-inf`/`nan`
		# that the Rust canonical row line (format_f64_17g) hashes, while C's
		# %g may print `Inf`/`-Inf`/`NaN` (job 00001367).
		if ($text =~ /\A([+-]?)(?:inf(?:inity)?|nan)\z/i) {
			$text = ($text =~ /nan\z/i) ? 'nan' : (($1 eq '-' ? '-' : '') . 'inf');
		}
		$text = '0' if $text eq '-0';
		return { t => 'real', v => $text };
	}
	if ($storage eq 'blob') {
		return { t => 'blob', v => unpack('H*', $value) };
	}
	return { t => 'text', v => "$value" };
}

# Walk one table in deterministic order, yielding batches of canonical row docs.
# With a rowid, keyset pagination (rowid > last) keeps large tables linear; a
# WITHOUT ROWID table pages by its primary-key (or full) column order.
# A TEXT cell whose bytes are not valid UTF-8 (binary payloads SQLite stored
# as text, e.g. cache.data on the live house DB) cannot be a jawnql Text:
# JSON::PP dies on it. Preserve the exact bytes as a blob instead, so the
# bundle stays hash-verifiable byte-for-byte.
sub fixup_text_cell {
	my ($cell) = @_;
	return $cell unless ref $cell eq 'HASH' && ($cell->{t} // '') eq 'text' && defined $cell->{v};
	my $v = $cell->{v};
	return $cell if utf8::is_utf8($v) && utf8::valid($v);
	if (utf8::is_utf8($v)) {
		my $bytes = $v;
		utf8::encode($bytes);
		return { t => 'blob', v => unpack('H*', $bytes) };
	}
	my $ok = eval { Encode::decode('UTF-8', $v, Encode::FB_CROAK); 1 };
	return $ok ? $cell : { t => 'blob', v => unpack('H*', $v) };
}

sub table_iter {
	my ($dbh, $table, $columns, $batch, $normalizer) = @_;
	$batch = 1000 unless defined $batch && $batch > 0;
	my $t = qident($table);
	my $has_rowid = table_has_rowid($dbh, $table);
	my @col_select;
	for my $i (0 .. $#$columns) {
		my $c = qident($columns->[$i]{name});
		push @col_select, "$c AS \"v$i\", typeof($c) AS \"t$i\"";
	}
	my @order_cols = map { $_->{name} } grep { $_->{pk} } @$columns;
	@order_cols = map { $_->{name} } @$columns unless @order_cols;
	my $order = $has_rowid ? 'rowid' : join(', ', map { qident($_) } @order_cols);
	my $last_rowid;
	my $offset = 0;
	my $first = 1;
	return sub {
		my ($sql, @bind);
		if ($has_rowid) {
			if ($first) {
				$sql = 'SELECT rowid AS "__jq_rowid", ' . join(', ', @col_select)
					. " FROM $t ORDER BY rowid LIMIT ?";
				@bind = ($batch);
			}
			else {
				$sql = 'SELECT rowid AS "__jq_rowid", ' . join(', ', @col_select)
					. " FROM $t WHERE rowid > ? ORDER BY rowid LIMIT ?";
				@bind = ($last_rowid, $batch);
			}
		}
		else {
			$sql = 'SELECT ' . join(', ', @col_select)
				. " FROM $t ORDER BY $order LIMIT ? OFFSET ?";
			@bind = ($batch, $offset);
			$offset += $batch;
		}
		$first = 0;
		my $rows = $dbh->selectall_arrayref($sql, { Slice => {} }, @bind);
		return undef unless $rows && @$rows;
		if ($has_rowid) {
			$last_rowid = $rows->[-1]->{'__jq_rowid'};
		}
		my @docs;
		for my $row (@$rows) {
			my %values;
			for my $i (0 .. $#$columns) {
				my $name = $columns->[$i]{name};
				my $storage = defined $row->{"t$i"} ? $row->{"t$i"} : 'null';
				my $raw = $row->{"v$i"};
				my $cell = $normalizer
					? eval { $normalizer->($table, $name, $columns->[$i]{type}, $storage, $raw) }
					: undef;
				$cell = typed_cell($storage, $raw) unless ref $cell eq 'HASH';
				$cell = fixup_text_cell($cell);
				$values{$name} = $cell;
			}
			my $doc = { values => \%values };
			if ($has_rowid) {
				$doc->{rowid} = '' . $row->{'__jq_rowid'};
			}
			push @docs, $doc;
		}
		return \@docs;
	};
}

sub resolve_normalizer {
	my ($name) = @_;
	return undef unless defined $name && length $name;
	fail('--normalizer must name a Module::function') unless $name =~ /\A(?:[A-Za-z_][A-Za-z0-9_]*::)*[A-Za-z_][A-Za-z0-9_]*\z/;
	if ($name =~ /\A(.+)::([^:]+)\z/) {
		my ($module, $func) = ($1, $2);
		(my $file = $module . '.pm') =~ s{::}{/}g;
		eval { require $file; 1 };
	}
	my $code = eval {
		no strict 'refs';
		my $ref = \&{$name};
		defined &{$name} ? $ref : undef;
	};
	fail("--normalizer $name is not a defined function") unless $code;
	return $code;
}

sub typed_declared_type {
	my ($native) = @_;
	return 'INTEGER'  if $native eq 'epoch_ms' || $native eq 'duration_ms' || $native eq 'integer';
	return 'REAL'     if $native eq 'money' || $native eq 'real' || $native eq 'numeric';
	return 'DOCUMENT' if $native eq 'document';
	return undef;
}

# The typed migration target schema (job 00000953): retype each table column
# whose catalog native_type maps to a native declared type, and simplify
# cast(col AS integer|real) index expressions to the plain column only when
# that column was retyped for the table (a cast on a still-VARCHAR column
# keeps its numeric-comparison semantics, so it is kept, not dropped).
# Returns (sql_text, stats). Virtual tables keep their arguments untouched.
sub typed_schema_sql {
	my ($dbh, $objects) = @_;
	my ($retyped, $indexes, $casts, $kept) = (0, 0, 0, 0);
	my %retyped_for;
	my @stmts;
	# Pass 1: retype table columns. sqlite_master orders an index before its
	# table, so every table's retyped columns must be known before the index
	# pass decides whether a cast can be dropped.
	for my $obj (@$objects) {
		my $sql = $obj->{sql};
		if ($obj->{type} eq 'table' && $sql !~ /\ACREATE\s+VIRTUAL\s+TABLE\b/is) {
			for my $col (@{ table_columns($dbh, $obj->{name}) }) {
				my $target = typed_declared_type($col->{native_type} // '');
				next unless defined $target;
				next if uc($col->{type} // '') eq $target;
				my $name = $col->{name};
				my $qname = quotemeta($name);
				my $n = ($sql =~ s/(?<![A-Za-z0-9_"]|\[)((?:"$qname"|\[$qname\]|$qname)(\s+))[A-Za-z_][A-Za-z0-9_]*(?:\s*\(\d+\))?/$1$target/i);
				if ($n) {
					$retyped++;
					$retyped_for{$obj->{name}}{$name} = 1;
				}
			}
		}
		push @stmts, { type => $obj->{type}, tbl_name => $obj->{tbl_name}, sql => $sql };
	}
	# Pass 2: simplify cast indexes over retyped columns; keep the rest.
	for my $st (@stmts) {
		next unless $st->{type} eq 'index';
		my $sql = $st->{sql};
		my $table = $st->{tbl_name};
		$table = $1 if !defined $table && $sql =~ /\bon\s+["\[]?(\w+)["\]]?\s*\(/i;
		my $simplified = 0;
		$sql =~ s{cast\(\s*(?:["\[]?(\w+)["\]]?\.)?["\[]?(\w+)["\]]?\s+as\s+(?:integer|real)\s*\)}{
			my ($qual, $col) = ($1, $2);
			my $orig = $&;
			my $t = defined $qual ? $qual : $table;
			if (defined $t && $retyped_for{$t}{$col}) {
				$simplified++;
				$col;
			} else {
				$kept++;
				$orig;
			}
		}gie;
		$st->{sql} = $sql;
		if ($simplified) {
			$indexes++;
			$casts += $simplified;
		}
	}
	for my $i (0 .. $#stmts) {
		$stmts[$i]{seq} = $i;
		my $sql = $stmts[$i]{sql};
		$stmts[$i]{sql} = ($sql =~ /;\s*\z/) ? $sql : ($sql . ';');
	}
	# Tables first, then indexes/views/triggers, so the typed schema can be
	# executed as a migration target in file order.
	my %rank = ('table' => 0, index => 1, view => 2, trigger => 3);
	my @typed_statements = map { $_->{sql} }
		sort { ($rank{ $a->{type} } // 9) <=> ($rank{ $b->{type} } // 9) || $a->{seq} <=> $b->{seq} }
		@stmts;
	return (join("\n", @typed_statements) . "\n", {
		columns_retyped          => $retyped,
		cast_indexes_simplified  => $indexes,
		cast_expressions_removed => $casts,
		cast_expressions_kept    => $kept,
	});
}

sub import_bundle {
	my (%arg) = @_;
	my $source = $arg{source};
	my $dest = $arg{dest};
	my $batch = $arg{batch} || 1000;
	fail('--dest DIR is required for an import') unless defined $dest && length $dest;
	my $dbh = open_source($source);
	make_path($dest, "$dest/data");
	my $json = JSON::PP->new->utf8->canonical;
	my $objects = read_objects($dbh);
	write_bytes("$dest/objects.json", $json->encode($objects) . "\n");
	my @sql = map {
		my $sql = $_->{sql};
		($sql =~ /;\s*\z/) ? $sql : ($sql . ';');
	} @$objects;
	write_bytes("$dest/schema.sql", join("\n", @sql) . "\n");
	my ($typed_sql, $typed_stats) = typed_schema_sql($dbh, $objects);
	write_bytes("$dest/typed_schema.sql", $typed_sql);
	my $typed_schema_sha = Digest::SHA::sha256_hex($typed_sql);
	my $schema_hash = Digest::SHA::sha256_hex($json->encode($objects));

	my $filter = $arg{tables} ? { map { $_ => 1 } @{ $arg{tables} } } : undef;
	my %tables;
	my %used_names;
	my ($total_rows, $total_bytes) = (0, 0);
	for my $obj (@$objects) {
		next unless $obj->{type} eq 'table';
		my $name = $obj->{name};
		next if $filter && !$filter->{$name};
		my $columns = table_columns($dbh, $name);
		my $file = 'data/' . safe_name($name, \%used_names) . '.jsonl';
		my $path = "$dest/$file";
		open my $fh, '>:raw', $path or fail("cannot write $path: $!");
		my $row_sha = Digest::SHA->new(256);
		my $count = 0;
		my $iter = table_iter($dbh, $name, $columns, $batch, $arg{normalizer});
		while (my $docs = $iter->()) {
			for my $doc (@$docs) {
				my $line = $json->encode($doc) . "\n";
				print {$fh} $line;
				$row_sha->add($line);
				$count++;
			}
		}
		close $fh or fail("close $path: $!");
		my $size = -s $path;
		$size = 0 unless defined $size;
		$tables{$name} = {
			file         => $file,
			file_sha256  => digest_file($path),
			bytes        => 0 + $size,
			row_count    => $count,
			row_hash     => $row_sha->hexdigest,
			rowid        => table_has_rowid($dbh, $name),
			virtual      => ($obj->{sql} =~ /\A\s*CREATE\s+VIRTUAL\s+TABLE\b/i ? 1 : 0),
			sql_sha256   => $obj->{sql_sha256},
			columns      => $columns,
		};
		$total_rows += $count;
		$total_bytes += $size;
	}

	my $manifest = {
		schema      => $IMPORT_SCHEMA,
		created_at  => time(),
		partial     => ($filter ? 1 : 0),
		source      => {
			basename       => (File::Spec->splitpath($source))[2],
			sqlite_version => '' . ($dbh->selectrow_array('select sqlite_version()') // ''),
			page_size      => 0 + ($dbh->selectrow_array('PRAGMA page_size') || 0),
			journal_mode   => '' . ($dbh->selectrow_array('PRAGMA journal_mode') // ''),
		},
		objects     => $objects,
		schema_hash => $schema_hash,
		typed_schema => {
			file                     => 'typed_schema.sql',
			sha256                   => $typed_schema_sha,
			columns_retyped          => $typed_stats->{columns_retyped},
			cast_indexes_simplified  => $typed_stats->{cast_indexes_simplified},
			cast_expressions_removed => $typed_stats->{cast_expressions_removed},
			cast_expressions_kept    => $typed_stats->{cast_expressions_kept},
		},
		tables      => \%tables,
		totals      => {
			tables => scalar(keys %tables),
			rows   => $total_rows,
			bytes  => $total_bytes,
		},
		normalization => {
			schema          => $NORMALIZE_SCHEMA,
			storage_classes => [ qw(null integer real text blob) ],
			normalizer      => defined $arg{normalizer_name} && length $arg{normalizer_name}
				? $arg{normalizer_name} : 'sqlite-storage-class',
			note            => 'typed value is {t,v}: null; integer/real as decimal strings; text as UTF-8; blob as lowercase hex; columns carry native_type from data_catalog_normalized_type',
		},
	};
	write_bytes("$dest/manifest.json", JSON::PP->new->utf8->canonical->pretty->encode($manifest));
	return $manifest;
}

sub verify_bundle {
	my (%arg) = @_;
	my $source = $arg{source};
	my $dest = $arg{dest};
	my $batch = $arg{batch} || 1000;
	fail('--dest DIR is required for --verify') unless defined $dest && length $dest;
	my $manifest_path = "$dest/manifest.json";
	fail("manifest not found: $manifest_path") unless -f $manifest_path;
	my $manifest = eval { JSON::PP->new->utf8->decode(read_bytes($manifest_path)) };
	fail("cannot parse $manifest_path: $@") unless ref $manifest eq 'HASH';
	fail('unsupported manifest schema: ' . ($manifest->{schema} // 'none'))
		unless ($manifest->{schema} // '') eq $IMPORT_SCHEMA;
	my $dbh = open_source($source);
	my @problems;

	# A bundle imported with --normalizer records it; verify the same way when
	# the caller did not name it again on the command line.
	if (!defined $arg{normalizer} && ref $manifest->{normalization} eq 'HASH') {
		my $name = $manifest->{normalization}->{normalizer} // '';
		if (length $name && $name ne 'sqlite-storage-class') {
			$arg{normalizer} = resolve_normalizer($name);
		}
	}

	my $objects = read_objects($dbh);
	my $source_schema_hash = Digest::SHA::sha256_hex(json_canon($objects));
	push @problems, 'schema_hash mismatch: source=' . $source_schema_hash
		. ' manifest=' . ($manifest->{schema_hash} // '')
		unless $source_schema_hash eq ($manifest->{schema_hash} // '');
	push @problems, 'schema objects differ from the manifest'
		unless json_canon($objects) eq json_canon($manifest->{objects} || []);

	# The typed migration target is recomputed from the source: its file hash
	# and simplification counts must still match the manifest.
	if (ref $manifest->{typed_schema} eq 'HASH') {
		my ($typed_sql, $typed_stats) = typed_schema_sql($dbh, $objects);
		my $typed_path = "$dest/typed_schema.sql";
		if (!-f $typed_path) {
			push @problems, "typed_schema.sql bundle file missing: $typed_path";
		}
		else {
			push @problems, 'typed_schema.sql sha256 mismatch'
				unless Digest::SHA::sha256_hex(read_bytes($typed_path)) eq ($manifest->{typed_schema}->{sha256} // '');
			push @problems, 'typed_schema.sql differs from the recomputed typed migration'
				unless Digest::SHA::sha256_hex($typed_sql) eq ($manifest->{typed_schema}->{sha256} // '');
			push @problems, 'typed_schema cast_indexes_simplified mismatch'
				unless ($typed_stats->{cast_indexes_simplified} // -1) == ($manifest->{typed_schema}->{cast_indexes_simplified} // -2);
			push @problems, 'typed_schema cast_expressions_kept mismatch'
				unless ($typed_stats->{cast_expressions_kept} // 0) == ($manifest->{typed_schema}->{cast_expressions_kept} // 0);
		}
	}

	my $mtables = $manifest->{tables} || {};
	my %source_tables = map { $_->{name} => 1 } grep { $_->{type} eq 'table' } @$objects;
	my %manifest_tables = map { $_ => 1 } keys %$mtables;
	for my $t (sort keys %$mtables) {
		my $entry = $mtables->{$t};
		unless ($source_tables{$t}) {
			push @problems, "table $t is in the manifest but missing from the source";
			next;
		}
		my $path = "$dest/" . ($entry->{file} // '');
		unless (-f $path) {
			push @problems, "table $t bundle file missing: $path";
			next;
		}
		my $file_sha = digest_file($path);
		push @problems, "table $t bundle file_sha256 mismatch"
			unless $file_sha eq ($entry->{file_sha256} // '');
		my $bundle_sha = Digest::SHA->new(256);
		my $bundle_rows = 0;
		open my $fh, '<:raw', $path or do {
			push @problems, "table $t cannot read bundle file: $!";
			next;
		};
		while (my $line = <$fh>) {
			$bundle_sha->add($line);
			$bundle_rows++;
		}
		close $fh;
		push @problems, "table $t bundle row_count mismatch ($bundle_rows vs " . ($entry->{row_count} // -1) . ")"
			unless $bundle_rows == ($entry->{row_count} // -1);
		push @problems, "table $t bundle row_hash mismatch"
			unless $bundle_sha->hexdigest eq ($entry->{row_hash} // '');

		my $columns = table_columns($dbh, $t);
		push @problems, "table $t columns differ from the manifest"
			unless json_canon($columns) eq json_canon($entry->{columns} || []);
		my $src_sha = Digest::SHA->new(256);
		my $src_rows = 0;
		my $iter = table_iter($dbh, $t, $columns, $batch, $arg{normalizer});
		while (my $docs = $iter->()) {
			for my $doc (@$docs) {
				my $line = json_canon($doc) . "\n";
				$src_sha->add($line);
				$src_rows++;
			}
		}
		push @problems, "table $t source row_count mismatch ($src_rows vs " . ($entry->{row_count} // -1) . ")"
			unless $src_rows == ($entry->{row_count} // -1);
		push @problems, "table $t source row_hash mismatch"
			unless $src_sha->hexdigest eq ($entry->{row_hash} // '');
	}
	if (!($manifest->{partial} || 0)) {
		for my $t (sort keys %source_tables) {
			push @problems, "source table $t is missing from the manifest"
				unless $manifest_tables{$t};
		}
	}
	return {
		ok         => @problems ? 0 : 1,
		mode       => 'verify',
		schema     => $IMPORT_SCHEMA,
		source     => $source,
		dest       => $dest,
		schema_hash => $source_schema_hash,
		tables     => scalar(keys %$mtables),
		problems   => \@problems,
	};
}

sub emit_report {
	my ($report, $opt) = @_;
	my $json = JSON::PP->new->utf8->canonical->encode($report) . "\n";
	write_bytes($opt->{report}, $json) if defined $opt->{report} && length $opt->{report};
	if ($opt->{json}) {
		# STDOUT carries the UTF-8 layer, so print characters: the report file
		# above keeps the exact UTF-8 bytes.
		print STDOUT JSON::PP->new->canonical->encode($report) . "\n";
		return;
	}
	if ($report->{ok}) {
		if (($report->{mode} // '') eq 'verify') {
			print "ok - $report->{schema} parity for $report->{tables} table(s) in $report->{dest} (schema $report->{schema_hash})\n";
		}
		else {
			print "ok - imported $report->{tables} table(s), $report->{rows} row(s), $report->{bytes} byte(s) to $report->{dest} (schema $report->{schema_hash})\n";
		}
		return;
	}
	print "mismatch - $report->{schema} parity failed for $report->{dest}\n";
	for my $problem (@{ $report->{problems} || [] }) {
		print "  - $problem\n";
		print STDERR "jawnql_import_sqlite: $problem\n";
	}
}

my (%opt, $help);
my @argv = @ARGV;
unless (GetOptionsFromArray(\@argv, \%opt,
	'source=s', 'dest=s', 'verify', 'batch=i', 'tables=s', 'normalizer=s',
	'report=s', 'json', 'help|h')) {
	fail('bad arguments (see --help)');
}
if ($opt{help}) {
	usage();
	exit 0;
}
my $ROOT = abs_path("$FindBin::Bin/..");
my $source = defined $opt{source} && length $opt{source} ? $opt{source} : "$ROOT/database/jawnos.db";
my $batch = $opt{batch} || 1000;
my $normalizer = resolve_normalizer($opt{normalizer});
if ($opt{verify}) {
	my $report = verify_bundle(
		source => $source, dest => $opt{dest}, batch => $batch, normalizer => $normalizer,
	);
	emit_report($report, \%opt);
	exit($report->{ok} ? 0 : 1);
}
my $tables;
if (defined $opt{tables} && length $opt{tables}) {
	$tables = [ grep { length } split /,/, $opt{tables} ];
}
my $manifest = import_bundle(
	source => $source, dest => $opt{dest}, batch => $batch,
	tables => $tables, normalizer => $normalizer,
	normalizer_name => $opt{normalizer},
);
my $report = {
	ok          => 1,
	mode        => 'import',
	schema      => $IMPORT_SCHEMA,
	source      => $source,
	dest        => $opt{dest},
	schema_hash => $manifest->{schema_hash},
	tables      => $manifest->{totals}->{tables},
	rows        => $manifest->{totals}->{rows},
	bytes       => $manifest->{totals}->{bytes},
	manifest    => "$opt{dest}/manifest.json",
};
emit_report($report, \%opt);
exit 0;

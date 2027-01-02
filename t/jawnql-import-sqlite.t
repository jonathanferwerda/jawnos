#!/usr/bin/perl
# tests-for: scripts/jawnql_import_sqlite.pl
# covers:    jawnql slice 10 (job 00000710): the SQLite importer writes the
#            migration bundle (objects, schema SQL, typed row JSONL, manifest
#            with per-table row count + row hash + file hash), preserves
#            SQLite storage classes and 64-bit integers/blobs/unicode/nulls,
#            handles quoted names, WITHOUT ROWID tables, empty tables and
#            batch paging, proves parity on a copy and against the original,
#            and --verify reports source and bundle tampering, missing tables
#            and partial imports. The --normalizer hook is exercised too.

use strict;
use warnings;
use utf8;

use FindBin;
use lib "$FindBin::Bin/lib", "t/lib";
use Test::More;
use DBI;
use Digest::SHA qw(sha256_hex);
use File::Copy qw(copy);
use File::Path qw(make_path);
use File::Temp qw(tempdir);
use JSON::PP ();

my $root = "$FindBin::Bin/..";
my $script = "$root/scripts/jawnql_import_sqlite.pl";
my $work = tempdir('jawnql-import-test-XXXXXX', TMPDIR => 1, CLEANUP => 1);
my $json = JSON::PP->new->utf8;

sub slurp_raw {
	my ($path) = @_;
	open my $fh, '<:raw', $path or return '';
	local $/;
	my $data = <$fh>;
	close $fh;
	return defined $data ? $data : '';
}

sub spew_raw {
	my ($path, $data) = @_;
	open my $fh, '>:raw', $path or die "write $path: $!";
	print {$fh} $data;
	close $fh;
}

my $seq = 0;
sub run_import {
	my (@args) = @_;
	my $out = "$work/out.$$." . (++$seq);
	my $err = "$out.err";
	my $cmd = join(' ', map { my $a = $_; $a =~ s/'/'\\''/g; "'$a'" } ($^X, $script, @args));
	my $rc = system("PERL5LIB='$work' $cmd > '$out' 2> '$err'") >> 8;
	my $stdout = slurp_raw($out);
	my $stderr = slurp_raw($err);
	unlink $out, $err;
	return ($rc, $stdout, $stderr);
}

# --- a source database with every storage class and odd shapes --------------

my $src = "$work/source.db";
{
	my $dbh = DBI->connect("dbi:SQLite:dbname=$src", '', '',
		{ RaiseError => 1, PrintError => 0, AutoCommit => 1, sqlite_unicode => 1 });
	$dbh->do(q{CREATE TABLE items (
		id INTEGER PRIMARY KEY, name TEXT, qty INTEGER, price REAL,
		blob_col BLOB, note TEXT, opt REAL, big INTEGER)});
	my $ins1 = $dbh->prepare(q{INSERT INTO items
		(id, name, qty, price, blob_col, note, opt, big)
		VALUES (?, ?, 42, 1.5, X'726177006279746573ff', '00123', NULL, 9223372036854775807)});
	$ins1->execute(1, "caf\x{e9} \x{2615}");
	$dbh->do(q{INSERT INTO items
		(id, name, qty, price, blob_col, note, opt, big)
		VALUES (2, 'plain', -7, -0.25, NULL, '', 2.5, -9223372036854775808)});
	my $ins = $dbh->prepare(q{INSERT INTO items
		(id, name, qty, price, blob_col, note, opt, big)
		VALUES (?, ?, ?, ?, X'00ff', ?, ?, ?)});
	for my $i (3 .. 30) {
		$ins->execute($i, "row $i", $i, $i + 0.5,
			($i % 2 ? '00123' : undef), ($i % 3 ? undef : 1.25), $i * 1_000_000);
	}
	$dbh->do(q{CREATE TABLE "odd name" ("col one" TEXT, "v""q" INTEGER)});
	$dbh->do(q{INSERT INTO "odd name" VALUES ('hello', 3)});
	$dbh->do(q{CREATE TABLE kv (k TEXT PRIMARY KEY, v BLOB) WITHOUT ROWID});
	$dbh->do(q{INSERT INTO kv (k, v) VALUES ('a', X'deadbeef')});
	$dbh->do(q{INSERT INTO kv (k, v) VALUES ('b', NULL)});
	$dbh->do(q{CREATE TABLE empty_t (id INTEGER PRIMARY KEY, x TEXT)});
	$dbh->do(q{CREATE INDEX idx_items_name ON items(name)});
	$dbh->do(q{CREATE VIEW item_names AS SELECT id, name FROM items});
	$dbh->do(q{CREATE TRIGGER items_ai AFTER INSERT ON items BEGIN SELECT 1; END});
	$dbh->disconnect;
}

my $copy = "$work/copy.db";
copy($src, $copy) or die "copy source: $!\n";
my $bundle = "$work/bundle";

# a normalizer hook module for the last subtest
spew_raw("$work/MyNorm.pm", <<'PM');
package MyNorm;
use strict;
use warnings;
sub normalize {
	my ($table, $column, $declared, $storage, $value) = @_;
	return undef unless $table eq 'odd name' && $column eq 'col one';
	return { t => 'text', v => 'N:' . (defined $value ? $value : '') };
}
1;
PM

# --- import the copy --------------------------------------------------------

my ($rc, $out, $err) = run_import('--source', $copy, '--dest', $bundle, '--batch', '7', '--json');
is($rc, 0, 'import exits 0 on the copy') or diag("$out$err");
my $report = eval { $json->decode($out) };
ok(ref $report eq 'HASH', 'import prints a JSON report') or diag($@);
is($report->{schema}, 'jawnql-import-sqlite/1', 'report names the bundle schema');
is($report->{mode}, 'import', 'report mode is import');
is($report->{tables}, 4, 'four tables imported (items, odd name, kv, empty_t)');
is($report->{rows}, 33, '33 rows imported');
like($report->{schema_hash}, qr/\A[0-9a-f]{64}\z/, 'schema hash is sha256');

my $manifest = $json->decode(slurp_raw("$bundle/manifest.json"));
is($manifest->{schema}, 'jawnql-import-sqlite/1', 'manifest schema');
is($manifest->{schema_hash}, $report->{schema_hash}, 'manifest carries the schema hash');
is($manifest->{totals}->{tables}, 4, 'manifest totals tables');
is($manifest->{totals}->{rows}, 33, 'manifest totals rows');
is($manifest->{normalization}->{schema}, 'jawnql-import-typed/1', 'manifest records typed normalization');
is($manifest->{normalization}->{normalizer}, 'sqlite-storage-class', 'default normalizer recorded');
is($manifest->{partial}, 0, 'a full import is not partial');

my $objects = $json->decode(slurp_raw("$bundle/objects.json"));
my %kinds = map { $_->{type} => 1 } @$objects;
ok($kinds{table} && $kinds{index} && $kinds{view} && $kinds{trigger}, 'objects include tables, index, view and trigger');
like(slurp_raw("$bundle/schema.sql"), qr/CREATE TABLE items/, 'schema.sql carries the object SQL');
like(slurp_raw("$bundle/schema.sql"), qr/CREATE VIEW item_names/, 'schema.sql carries the view');

my $items = $manifest->{tables}->{items};
is($items->{row_count}, 30, 'items row count');
like($items->{row_hash}, qr/\A[0-9a-f]{64}\z/, 'items row hash is sha256');
is($items->{rowid}, 1, 'items is a rowid table');
is($items->{virtual}, 0, 'items is not virtual');
is(-s "$bundle/$items->{file}" > 0, 1, 'items bundle file exists');
is(scalar @{ $items->{columns} }, 8, 'items columns recorded');
my %item_cols = map { $_->{name} => $_ } @{ $items->{columns} };
is($item_cols{id}->{native_type}, 'integer', 'manifest column carries native_type (INTEGER)');
is($item_cols{price}->{native_type}, 'money', 'manifest column carries native_type (money hint)');
is($item_cols{name}->{native_type}, 'text', 'manifest column carries native_type (TEXT)');
is($item_cols{blob_col}->{native_type}, 'blob', 'manifest column carries native_type (BLOB)');
is($manifest->{tables}->{kv}->{rowid}, 0, 'kv is WITHOUT ROWID');
is($manifest->{tables}->{empty_t}->{row_count}, 0, 'empty table has zero rows');
is($manifest->{tables}->{empty_t}->{row_hash}, sha256_hex(''), 'empty table has the empty hash');
ok(ref $manifest->{tables}->{'odd name'} eq 'HASH', 'quoted table name is preserved');

# typed rows: storage classes, nulls, unicode, blobs, 64-bit integers
my %items_by_rowid;
open my $ifh, '<:raw', "$bundle/$items->{file}" or die "open items bundle: $!";
while (my $line = <$ifh>) {
	my $doc = $json->decode($line);
	$items_by_rowid{$doc->{rowid}} = $doc->{values};
}
close $ifh;
is(scalar keys %items_by_rowid, 30, 'items bundle has 30 typed rows');
is($items_by_rowid{1}->{name}->{t}, 'text', 'unicode name is text');
is($items_by_rowid{1}->{name}->{v}, "caf\x{e9} \x{2615}", 'unicode text survives the bundle');
is_deeply($items_by_rowid{1}->{qty}, { t => 'integer', v => '42' }, 'integer keeps its storage class and value');
is_deeply($items_by_rowid{1}->{price}, { t => 'real', v => '1.5' }, 'real keeps its storage class');
is_deeply($items_by_rowid{1}->{blob_col}, { t => 'blob', v => '726177006279746573ff' }, 'blob is lowercase hex');
is_deeply($items_by_rowid{1}->{note}, { t => 'text', v => '00123' }, 'numeric-looking text stays text');
is_deeply($items_by_rowid{1}->{opt}, { t => 'null' }, 'NULL is typed null');
is_deeply($items_by_rowid{1}->{big}, { t => 'integer', v => '9223372036854775807' }, '64-bit max integer is exact');
is_deeply($items_by_rowid{2}->{big}, { t => 'integer', v => '-9223372036854775808' }, '64-bit min integer is exact');
is_deeply($items_by_rowid{2}->{blob_col}, { t => 'null' }, 'missing blob is null');
is_deeply($items_by_rowid{2}->{note}, { t => 'text', v => '' }, 'empty string is text, not null');
is_deeply($items_by_rowid{2}->{price}, { t => 'real', v => '-0.25' }, 'negative real is exact');

my %kv_docs;
open my $kfh, '<:raw', "$bundle/$manifest->{tables}->{kv}->{file}" or die "open kv bundle: $!";
while (my $line = <$kfh>) {
	my $doc = $json->decode($line);
	$kv_docs{ $doc->{values}->{k}->{v} } = $doc;
}
close $kfh;
ok(!exists $kv_docs{a}->{rowid}, 'WITHOUT ROWID rows carry no rowid');
is_deeply($kv_docs{a}->{values}->{v}, { t => 'blob', v => 'deadbeef' }, 'WITHOUT ROWID blob preserved');
is_deeply($kv_docs{b}->{values}->{v}, { t => 'null' }, 'WITHOUT ROWID null preserved');

# --- verify proves parity on the copy and against the original --------------

($rc, $out, $err) = run_import('--verify', '--source', $copy, '--dest', $bundle, '--json');
is($rc, 0, 'verify exits 0 on the copied source') or diag("$out$err");
my $verify = eval { $json->decode($out) };
is($verify->{ok}, 1, 'verify reports parity');
is_deeply($verify->{problems}, [], 'verify has no problems');
is($verify->{tables}, 4, 'verify checks four tables');

($rc, $out, $err) = run_import('--verify', '--source', $src, '--dest', $bundle, '--json');
is($rc, 0, 'the original source verifies against the copy bundle');

# --- tampered source: row-hash mismatch names the table ---------------------

{
	my $dbh = DBI->connect("dbi:SQLite:dbname=$copy", '', '',
		{ RaiseError => 1, PrintError => 0, AutoCommit => 1 });
	$dbh->do('UPDATE items SET qty = 43 WHERE id = 1');
	$dbh->disconnect;
}
($rc, $out, $err) = run_import('--verify', '--source', $copy, '--dest', $bundle, '--json');
is($rc, 1, 'verify exits 1 after a source row changes');
$verify = $json->decode($out);
is($verify->{ok}, 0, 'verify reports failure');
like(join("\n", @{ $verify->{problems} }), qr/table items source row_hash mismatch/, 'the changed table is named');
{
	my $dbh = DBI->connect("dbi:SQLite:dbname=$copy", '', '',
		{ RaiseError => 1, PrintError => 0, AutoCommit => 1 });
	$dbh->do('UPDATE items SET qty = 42 WHERE id = 1');
	$dbh->disconnect;
}
($rc, $out, $err) = run_import('--verify', '--source', $copy, '--dest', $bundle, '--json');
is($rc, 0, 'verify passes again after the row is restored');

# --- an extra source table is reported on a full import ---------------------

{
	my $dbh = DBI->connect("dbi:SQLite:dbname=$copy", '', '',
		{ RaiseError => 1, PrintError => 0, AutoCommit => 1 });
	$dbh->do('CREATE TABLE extra_t (id INTEGER PRIMARY KEY)');
	$dbh->disconnect;
}
($rc, $out, $err) = run_import('--verify', '--source', $copy, '--dest', $bundle, '--json');
is($rc, 1, 'verify exits 1 when the source gains a table');
$verify = $json->decode($out);
like(join("\n", @{ $verify->{problems} }), qr/source table extra_t is missing from the manifest/,
	'the extra table is named');
{
	my $dbh = DBI->connect("dbi:SQLite:dbname=$copy", '', '',
		{ RaiseError => 1, PrintError => 0, AutoCommit => 1 });
	$dbh->do('DROP TABLE extra_t');
	$dbh->disconnect;
}

# --- tampered bundle file is caught -----------------------------------------

my $items_path = "$bundle/$items->{file}";
my $original_bundle = slurp_raw($items_path);
spew_raw($items_path, $original_bundle . "{}\n");
($rc, $out, $err) = run_import('--verify', '--source', $copy, '--dest', $bundle, '--json');
is($rc, 1, 'verify exits 1 after a bundle file changes');
$verify = $json->decode($out);
like(join("\n", @{ $verify->{problems} }), qr/table items bundle file_sha256 mismatch/,
	'the tampered bundle file is named');
spew_raw($items_path, $original_bundle);

# --- a partial --tables import verifies only what it imported ---------------

my $partial = "$work/partial";
($rc, $out, $err) = run_import('--source', $copy, '--dest', $partial, '--tables', 'items', '--json');
is($rc, 0, 'a --tables import exits 0') or diag("$out$err");
my $partial_manifest = $json->decode(slurp_raw("$partial/manifest.json"));
is($partial_manifest->{partial}, 1, 'the partial bundle is marked partial');
is($partial_manifest->{totals}->{tables}, 1, 'only the named table is imported');
is($partial_manifest->{totals}->{rows}, 30, 'the named table rows are imported');
($rc, $out, $err) = run_import('--verify', '--source', $copy, '--dest', $partial, '--json');
is($rc, 0, 'the partial bundle verifies against the full source');

# --- the typed normalizer hook ----------------------------------------------

my $norm_bundle = "$work/norm";
($rc, $out, $err) = run_import('--source', $copy, '--dest', $norm_bundle,
	'--tables', 'odd name', '--normalizer', 'MyNorm::normalize', '--json');
is($rc, 0, 'a --normalizer import exits 0') or diag("$out$err");
my $norm_manifest = $json->decode(slurp_raw("$norm_bundle/manifest.json"));
is($norm_manifest->{normalization}->{normalizer}, 'MyNorm::normalize', 'the normalizer is recorded');
my @norm_rows = map { $json->decode($_) } split /\n/, slurp_raw("$norm_bundle/" . $norm_manifest->{tables}->{'odd name'}->{file});
is_deeply($norm_rows[0]->{values}->{'col one'}, { t => 'text', v => 'N:hello' },
	'the normalizer transformed the cell');
is_deeply($norm_rows[0]->{values}->{'v"q'}, { t => 'integer', v => '3' },
	'the default typed value is kept for other cells');
($rc, $out, $err) = run_import('--verify', '--source', $copy, '--dest', $norm_bundle, '--json');
is($rc, 0, 'verify resolves the recorded normalizer automatically') or diag("$out$err");

# --- the concrete catalog typed normalizer --------------------------------

my $typed_db = "$work/typed.db";
{
	my $dbh = DBI->connect("dbi:SQLite:dbname=$typed_db", '', '',
		{ RaiseError => 1, PrintError => 0, AutoCommit => 1, sqlite_unicode => 1 });
	$dbh->do(q{CREATE TABLE typed_events (
		id INTEGER PRIMARY KEY, timestamp VARCHAR(25), duration VARCHAR(25),
		total VARCHAR(25), title TEXT, blank VARCHAR(25), junk VARCHAR(25),
		raw_col BLOB, measures LONGTEXT, data DOCUMENT)});
	$dbh->do(q{INSERT INTO typed_events
		(id, timestamp, duration, total, title, blank, junk, raw_col, measures, data)
		VALUES (1, '001700000000000', '250', '12.50', 'hello', '', 'abc', X'726177',
			'[{"steps":5}]', '{"a":1}')});
	$dbh->do(q{INSERT INTO typed_events (id) VALUES (2)});
	$dbh->disconnect;
}
my $typed_bundle = "$work/typed";
($rc, $out, $err) = run_import('--source', $typed_db, '--dest', $typed_bundle,
	'--normalizer', 'subs::data_catalog_import_normalizer', '--json');
is($rc, 0, 'the catalog normalizer import exits 0') or diag("$out$err");
my $typed_manifest = $json->decode(slurp_raw("$typed_bundle/manifest.json"));
is($typed_manifest->{normalization}->{normalizer}, 'subs::data_catalog_import_normalizer',
	'the catalog normalizer is recorded');
my %typed_cols = map { $_->{name} => $_ } @{ $typed_manifest->{tables}->{typed_events}->{columns} };
is($typed_cols{timestamp}->{native_type}, 'epoch_ms', 'manifest exposes the epoch_ms native_type');
is($typed_cols{duration}->{native_type}, 'duration_ms', 'manifest exposes the duration_ms native_type');
is($typed_cols{total}->{native_type}, 'money', 'manifest exposes the money native_type');
is($typed_cols{title}->{native_type}, 'text', 'manifest exposes the text native_type');
is($typed_cols{measures}->{native_type}, 'document', 'manifest exposes the document native_type for a live JSON column');
is($typed_cols{data}->{native_type}, 'document', 'manifest exposes the document native_type for a declared DOCUMENT column');
my @typed_rows = map { $json->decode($_) } split /\n/, slurp_raw("$typed_bundle/" . $typed_manifest->{tables}->{typed_events}->{file});
is_deeply($typed_rows[0]->{values}->{timestamp}, { t => 'integer', v => '1700000000000' },
	'typed import: epoch_ms VARCHAR text becomes canonical integer');
is_deeply($typed_rows[0]->{values}->{duration}, { t => 'integer', v => '250' },
	'typed import: duration_ms VARCHAR text becomes integer');
is_deeply($typed_rows[0]->{values}->{total}, { t => 'real', v => '12.5' },
	'typed import: money VARCHAR text becomes canonical real');
is_deeply($typed_rows[0]->{values}->{title}, { t => 'text', v => 'hello' },
	'typed import: text stays text');
is_deeply($typed_rows[0]->{values}->{blank}, { t => 'text', v => '' },
	'typed import: empty string stays empty text');
is_deeply($typed_rows[0]->{values}->{junk}, { t => 'text', v => 'abc' },
	'typed import: non-numeric text falls back to text');
is_deeply($typed_rows[0]->{values}->{raw_col}, { t => 'blob', v => '726177' },
	'typed import: blob stays lowercase hex');
is_deeply($typed_rows[0]->{values}->{measures}, { t => 'text', v => '[{"steps":5}]' },
	'typed import: document JSON text keeps its storage class at the SQLite edge');
is_deeply($typed_rows[0]->{values}->{data}, { t => 'text', v => '{"a":1}' },
	'typed import: declared DOCUMENT JSON text keeps its storage class');
is_deeply($typed_rows[1]->{values}->{timestamp}, { t => 'null' },
	'typed import: SQLite NULL stays null');
is_deeply($typed_rows[1]->{values}->{total}, { t => 'null' },
	'typed import: SQLite NULL money stays null');
($rc, $out, $err) = run_import('--verify', '--source', $typed_db, '--dest', $typed_bundle, '--json');
is($rc, 0, 'verify resolves the recorded catalog normalizer automatically') or diag("$out$err");

# --- typed schema migration + live-schema import parity (job 00000953) -----
# A VARCHAR-schema source with cast() expression indexes is imported from a
# COPY; the bundle's typed_schema.sql retypes the epoch/real columns and
# simplifies the indexes, and plain-column queries on a database built from
# that typed schema return the same rows as the cast queries on the source.

my $mig_src = "$work/mig_source.db";
{
	my $dbh = DBI->connect("dbi:SQLite:dbname=$mig_src", '', '',
		{ RaiseError => 1, PrintError => 0, AutoCommit => 1, sqlite_unicode => 1 });
	$dbh->do(q{CREATE TABLE events (
		id INTEGER PRIMARY KEY, timestamp VARCHAR(25), at VARCHAR(25),
		latitude VARCHAR(25), total VARCHAR(25), label TEXT, warranty VARCHAR(25),
		raw_count VARCHAR(25))});
	$dbh->do(q{CREATE INDEX idx_ev_ts ON events (cast(timestamp AS integer))});
	$dbh->do(q{CREATE INDEX idx_ev_at ON events (label, cast(at AS integer))});
	$dbh->do(q{CREATE INDEX idx_ev_geo ON events (cast(latitude AS real), cast(timestamp AS integer))});
	$dbh->do(q{CREATE INDEX idx_ev_w ON events (cast(warranty AS integer))});
	$dbh->do(q{CREATE INDEX idx_ev_raw ON events (cast(raw_count AS integer))});
	my $ins = $dbh->prepare('INSERT INTO events VALUES (?, ?, ?, ?, ?, ?, ?, ?)');
	$ins->execute(1, '1700000000000', '1700000001000', '51.5', '12.50', 'a', '1800000000000', '3');
	$ins->execute(2, '999999999999', '999999999000', '40.25', '3', 'b', undef, '42');
	$ins->execute(3, '1700000002000', undef, '-0.5', '0', 'a', undef, '0');
	# Binary bytes stored as TEXT (like live cache.data): not valid UTF-8, so
	# the bundle must carry them as blob hex instead of dying in JSON encoding.
	$dbh->do(q{CREATE TABLE bin_t (id INTEGER PRIMARY KEY, payload TEXT)});
	$dbh->do(q{INSERT INTO bin_t VALUES (1, CAST(X'f3726c05' AS TEXT))});
	$dbh->disconnect;
}
my $mig_copy = "$work/mig_copy.db";
copy($mig_src, $mig_copy) or die "copy mig source: $!\n";
my $mig_bundle = "$work/mig_bundle";
($rc, $out, $err) = run_import('--source', $mig_copy, '--dest', $mig_bundle,
	'--normalizer', 'subs::data_catalog_import_normalizer', '--json');
is($rc, 0, 'typed-migration import exits 0 on the copy') or diag("$out$err");
my $mig_manifest = $json->decode(slurp_raw("$mig_bundle/manifest.json"));
is($mig_manifest->{typed_schema}->{cast_indexes_simplified}, 4,
	'typed schema simplifies the four cast indexes over retyped columns');
is($mig_manifest->{typed_schema}->{cast_expressions_removed}, 5,
	'typed schema removes five cast expressions');
is($mig_manifest->{typed_schema}->{columns_retyped}, 5,
	'typed schema retypes timestamp/at/latitude/total/warranty');
is($mig_manifest->{typed_schema}->{cast_expressions_kept}, 1,
	'typed schema keeps the cast on a column that stayed VARCHAR');
like($mig_manifest->{typed_schema}->{sha256}, qr/\A[0-9a-f]{64}\z/, 'typed schema sha256 recorded');
my $typed_sql_text = slurp_raw("$mig_bundle/typed_schema.sql");
like($typed_sql_text, qr/timestamp INTEGER/, 'typed schema: epoch VARCHAR becomes INTEGER');
like($typed_sql_text, qr/"?at"?\s+INTEGER/, 'typed schema: at VARCHAR becomes INTEGER');
like($typed_sql_text, qr/latitude REAL/, 'typed schema: latitude VARCHAR becomes REAL');
like($typed_sql_text, qr/total REAL/, 'typed schema: money VARCHAR becomes REAL');
unlike($typed_sql_text, qr/cast\((?:timestamp|at|latitude|warranty)\b/i,
	'typed schema drops every cast over a retyped column');
like($typed_sql_text, qr/CREATE INDEX idx_ev_raw ON events \(cast\(raw_count AS integer\)\)/,
	'the cast on a still-VARCHAR column is kept, not simplified');
like($typed_sql_text, qr/CREATE INDEX idx_ev_geo ON events \(latitude, timestamp\)/,
	'typed schema index is a plain-column index');
like(slurp_raw("$mig_bundle/schema.sql"), qr/cast\(timestamp AS integer\)/i,
	'the original cast-index schema is kept beside the typed one');
($rc, $out, $err) = run_import('--verify', '--source', $mig_copy, '--dest', $mig_bundle, '--json');
is($rc, 0, 'typed-migration bundle verifies against the copy') or diag("$out$err");
my @bin_rows = map { $json->decode($_) }
	grep { length } split /\n/, slurp_raw("$mig_bundle/data/bin_t.jsonl");
is_deeply($bin_rows[0]->{values}->{payload}, { t => 'blob', v => 'f3726c05' },
	'invalid-UTF-8 TEXT cell is preserved as blob hex');

# Build a database from the typed schema, load the normalized typed rows,
# and prove the plain-column queries return the source cast-query rows.
my $typed_mig_db = "$work/mig_typed.db";
{
	my $dbh = DBI->connect("dbi:SQLite:dbname=$typed_mig_db", '', '',
		{ RaiseError => 1, PrintError => 0, AutoCommit => 1, sqlite_unicode => 1 });
	for my $stmt (grep { /\S/ } split /;\s*\n/, $typed_sql_text) {
		$dbh->do($stmt);
	}
	my @docs = map { $json->decode($_) }
		grep { length } split /\n/, slurp_raw("$mig_bundle/data/events.jsonl");
	my $colnames = [qw(id timestamp at latitude total label warranty raw_count)];
	my $ins = $dbh->prepare('INSERT INTO events VALUES (?, ?, ?, ?, ?, ?, ?, ?)');
	for my $doc (@docs) {
		my @vals;
		for my $col (@$colnames) {
			my $cell = $doc->{values}->{$col};
			push @vals,
				$cell->{t} eq 'null'    ? undef
				: $cell->{t} eq 'integer' ? 0 + $cell->{v}
				: $cell->{t} eq 'real'    ? 0 + $cell->{v}
				: $cell->{t} eq 'blob'    ? pack('H*', $cell->{v})
				: $cell->{v};
		}
		$ins->execute(@vals);
	}
	$dbh->disconnect;
}
my $mig_src_dbh = DBI->connect("dbi:SQLite:dbname=$mig_copy", '', '',
	{ RaiseError => 1, PrintError => 0, AutoCommit => 1 });
my $mig_typed_dbh = DBI->connect("dbi:SQLite:dbname=$typed_mig_db", '', '',
	{ RaiseError => 1, PrintError => 0, AutoCommit => 1 });
my @parity_pairs = (
	['epoch range by cast order',
	 'SELECT id FROM events WHERE cast(timestamp AS integer) BETWEEN 1000000000000 AND 1800000000000 ORDER BY cast(timestamp AS integer), id',
	 'SELECT id FROM events WHERE timestamp BETWEEN 1000000000000 AND 1800000000000 ORDER BY timestamp, id'],
	['geo + epoch order',
	 'SELECT id FROM events ORDER BY cast(latitude AS real), cast(timestamp AS integer), id',
	 'SELECT id FROM events ORDER BY latitude, timestamp, id'],
	['label + at range',
	 "SELECT id FROM events WHERE label = 'a' AND cast(at AS integer) >= 1700000000500 ORDER BY cast(at AS integer), id",
	 "SELECT id FROM events WHERE label = 'a' AND at >= 1700000000500 ORDER BY at, id"],
	['warranty range',
	 'SELECT id FROM events WHERE cast(warranty AS integer) > 0 ORDER BY cast(warranty AS integer), id',
	 'SELECT id FROM events WHERE warranty > 0 ORDER BY warranty, id'],
	['kept cast on raw_count',
	 'SELECT id FROM events WHERE cast(raw_count AS integer) > 0 ORDER BY cast(raw_count AS integer), id',
	 'SELECT id FROM events WHERE cast(raw_count AS integer) > 0 ORDER BY cast(raw_count AS integer), id'],
);
for my $pair (@parity_pairs) {
	my ($name, $src_sql, $typed_q) = @$pair;
	my $src_rows = $mig_src_dbh->selectcol_arrayref($src_sql);
	my $typed_rows = $mig_typed_dbh->selectcol_arrayref($typed_q);
	is_deeply([map { "$_" } @$typed_rows], [map { "$_" } @$src_rows],
		"parity: $name returns identical rows on the typed schema");
}
$mig_src_dbh->disconnect;
$mig_typed_dbh->disconnect;

# --- non-finite REALs use the canonical lowercase spelling (job 00001367) ---

{
	my $nf_src = "$work/nonfinite.db";
	my $dbh = DBI->connect("dbi:SQLite:dbname=$nf_src", '', '',
		{ RaiseError => 1, PrintError => 0, AutoCommit => 1 });
	$dbh->do('CREATE TABLE reals (id INTEGER PRIMARY KEY, r REAL)');
	$dbh->do('INSERT INTO reals (id, r) VALUES (1, 9e999)');
	$dbh->do('INSERT INTO reals (id, r) VALUES (2, -9e999)');
	$dbh->do('INSERT INTO reals (id, r) VALUES (3, 2.5)');
	$dbh->disconnect;
	my $nf_bundle = "$work/nonfinite-bundle";
	my ($nf_rc, $nf_out, $nf_err) = run_import('--source', $nf_src, '--dest', $nf_bundle, '--json');
	is($nf_rc, 0, 'import exits 0 on a source holding non-finite REALs') or diag("$nf_out$nf_err");
	my $nf_manifest = $json->decode(slurp_raw("$nf_bundle/manifest.json"));
	my $nf_file = $nf_bundle . '/' . $nf_manifest->{tables}->{reals}->{file};
	my $nf_body = slurp_raw($nf_file);
	like($nf_body, qr/\{"t":"real","v":"inf"\}/,
		'a +Inf REAL is spelled "inf" like the Rust canonical row line');
	like($nf_body, qr/\{"t":"real","v":"-inf"\}/, 'a -Inf REAL is spelled "-inf"');
	is($nf_manifest->{tables}->{reals}->{row_hash}, sha256_hex($nf_body),
		'the row hash covers the canonical lowercase non-finite spelling');
	my ($vf_rc, $vf_out, $vf_err) = run_import('--verify', '--source', $nf_src, '--dest', $nf_bundle, '--json');
	is($vf_rc, 0, 'verify exits 0 on the non-finite REAL bundle') or diag("$vf_out$vf_err");
	my $nf_verify = eval { $json->decode($vf_out) };
	is($nf_verify->{ok}, 1, 'verify reports parity for non-finite REALs');
}

# --- bad arguments ----------------------------------------------------------

($rc, $out, $err) = run_import('--source', $copy, '--json');
is($rc, 2, 'import without --dest exits 2');
($rc, $out, $err) = run_import('--source', "$work/missing.db", '--dest', "$work/nope", '--json');
is($rc, 2, 'a missing source exits 2');
($rc, $out, $err) = run_import('--verify', '--source', $copy, '--dest', "$work/no-bundle", '--json');
is($rc, 2, 'verify with no manifest exits 2');

done_testing();

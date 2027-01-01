#!/usr/bin/perl
# tests-for: engine/crates/jawnql-bench/ engine/crates/jawnql-bench/src/lib.rs engine/crates/jawnql-bench/src/sqlite.rs engine/crates/jawnql-bench/src/bench.rs engine/crates/jawnql-bench/Cargo.toml engine/crates/jawnql-cli/src/bench.rs
# covers:    the jawnql benchmark/measurement crate, and the crate's unit
#            tests. Like the web/video/audio engine wrappers (t/2105,
#            t/510, t/332), the cargo tests run here so they gate every
#            landing that touches this crate; t/jawnql-workspace.t pins
#            that every jawnql member has such a wrapper.

use strict;
use warnings;

use Cwd qw(abs_path);
use FindBin;
use lib "$FindBin::Bin/lib", "t/lib";
use Test::More;

my $root = abs_path("$FindBin::Bin/..");
my $manifest = "$root/engine/Cargo.toml";
my $crate = "$root/engine/crates/jawnql-bench";

sub slurp {
	my ($path) = @_;
	open my $fh, '<', $path or die "read $path: $!\n";
	local $/;
	my $text = <$fh>;
	close $fh;
	return defined $text ? $text : '';
}

my $lib = slurp("$crate/src/lib.rs");
my $cargo_toml = slurp("$crate/Cargo.toml");
like($cargo_toml, qr/^name = "jawnql-bench"$/m, 'the crate manifest names jawnql-bench');
like($cargo_toml, qr/jawnql-types = \{ path = "\.\.\/jawnql-types" \}/, 'bench depends on jawnql-types');
like($lib, qr/pub const CRATE_NAME: &str = "jawnql-bench";/, 'crate name constant is public');
like(slurp("$crate/src/bench.rs"), qr/fn load_fts_content\(/, 'FTS5 virtual tables load their content rows for the bench');
like(slurp("$crate/src/sqlite.rs"), qr/pub rowids: Vec<i64>/, 'loaded tables carry their SQLite rowids');
like(slurp("$crate/src/bench.rs"), qr/for schema in schemas\.values\(\)/, 'bench catalog adds unreferenced SQLite tables for schema probes');
like(slurp("$crate/src/bench.rs"), qr/fn sql_referenced_tables\(/, 'bench scans every SQL table source, not only the outer FROM');
like(slurp("$crate/src/bench.rs"), qr/sql_referenced_tables\(&sql\)/, 'pass 1 loads subquery and comma-FROM tables');
like(slurp("$crate/src/sqlite.rs"), qr/pub fn master_rows\(/, 'the reader keeps every sqlite_master row verbatim');
like(slurp("$crate/src/bench.rs"), qr/set_sqlite_master_rows\(master_rows\)/, 'the bench schema map installs the source sqlite_master rows');
like(slurp("$crate/src/bench.rs"), qr/Table::with_rowids\(&loaded\.name, &column_refs, loaded\.rows, loaded\.rowids\)/, 'loaded tables preserve their SQLite rowids');

# Non-UTF-8 TEXT byte fidelity (job 00001256).
like(slurp("$crate/src/sqlite.rs"), qr/Err\(_\) => Cell::RawText\(bytes\.to_vec\(\)\)/, 'non-UTF-8 TEXT is carried byte-exact as a RawText cell (TEXT storage class), not U+FFFD');
like(slurp("$crate/src/sqlite.rs"), qr/fn non_utf8_text_records_keep_raw_bytes_as_raw_text/, 'a crate test pins byte-exact non-UTF-8 TEXT decoding as RawText');
like(slurp("$crate/src/sqlite.rs"), qr/Value::RawText\(value\.clone\(\)\)/, 'the reader exposes non-UTF-8 TEXT as Value::RawText');
like(slurp("$crate/src/bench.rs"), qr/Value::RawText\(bytes\) => Json::String\(latin1_string\(bytes\)\)/, 'RawText exports Latin-1 in rows_to_json');
like(slurp("$crate/src/bench.rs"), qr/Value::RawText\(bytes\) => format!/, 'RawText hashes byte-exact in canonical JSON');
like(slurp("$crate/src/bench.rs"), qr/fn latin1_string\(/, 'non-UTF-8 bytes and BLOBs export Latin-1 like Perl byte strings');
like(slurp("$crate/src/bench.rs"), qr/fn binary_text_bytes_stay_byte_exact_in_canonical_json_and_rows/, 'a crate test pins byte-exact canonical JSON and row export');
my $text_scorecard = slurp("$root/docs/jawnql-scorecard.md");
like($text_scorecard, qr/jawnql-bench non-UTF-8 TEXT byte fidelity \(job 00001256\)/, 'the scorecard records the non-UTF-8 TEXT fidelity row');
like($text_scorecard, qr/1a071aef5bef0f2d3cd92a36f3550ae695868c214200a894a7771b5ade82d770/, 'the scorecard records the matching cache digest');
like($text_scorecard, qr/non-UTF-8 TEXT byte-text Value \(job 00001272\)/, 'the scorecard records the byte-text Value row');

my $cargo = $ENV{'CARGO'} || '';
if (!length $cargo) {
	my $on_path = grep { -x "$_/cargo" } split /:/, ($ENV{'PATH'} || '');
	$cargo = $on_path ? 'cargo'
		: (-x "$ENV{'HOME'}/.cargo/bin/cargo" ? "$ENV{'HOME'}/.cargo/bin/cargo" : '');
}
SKIP: {
	skip 'no cargo toolchain on this machine', 2 unless length $cargo;
	my $out = `'$cargo' test --offline --manifest-path '$manifest' -p jawnql-bench 2>&1`;
	is($? >> 8, 0, 'cargo test --offline -p jawnql-bench passes') or diag($out);
	like($out, qr/test result: ok\. \d+ passed/, 'the bench crate unit tests passed');
}

done_testing();

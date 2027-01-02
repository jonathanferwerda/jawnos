# tests-for: engine/crates/jawnql-functions/ engine/crates/jawnql-functions/src/lib.rs
# covers:    jawnql slice 4 (job 704, docs/jawnql.md) part 1 (functions):
#            SQLite storage-class values and ordering, scalar functions
#            (coalesce/substr/like/glob/round/...), CAST prefix rules,
#            aggregates with SQLite empty-set rules, unix-ms date/strftime
#            conversion, and the JSON1 subset, plus the crate's unit tests.

use strict;
use warnings;

use Cwd qw(abs_path);
use FindBin;
use lib "$FindBin::Bin/lib", "t/lib";
use Test::More;

my $root = abs_path("$FindBin::Bin/..");
my $manifest = "$root/engine/Cargo.toml";
my $crate = "$root/engine/crates/jawnql-functions";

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
like($cargo_toml, qr/^name = "jawnql-functions"$/m, 'the crate manifest names jawnql-functions');
like($lib, qr/pub enum Value \{/, 'storage-class value enum is public');
like($lib, qr/pub fn cmp_values\(/, 'SQLite ordering is public');
like($lib, qr/pub fn cast_value\(/, 'CAST implementation is public');
like($lib, qr/pub fn eval_scalar\(/, 'scalar evaluator is public');
like($lib, qr/pub fn eval_aggregate\(/, 'aggregate evaluator is public');
like($lib, qr/pub struct DistinctCounter \{/, 'the distinct counter is public');
like($lib, qr/distinct_counter_rehashes_as_distinct_keys_grow/, 'the distinct counter rehash test is pinned');
like($lib, qr/FUNC_UNKNOWN_FUNCTION/, 'unknown-function stable code is carried');
like($lib, qr/FUNC_INVALID_JSON/, 'invalid-JSON stable code is carried');
like($lib, qr/pub fn like_match\(/, 'LIKE matcher is public');
like($lib, qr/pub fn glob_match\(/, 'GLOB matcher is public');
like($lib, qr/pub fn datetime_from_unix_ms\(/, 'unix-ms date conversion is public');
like($lib, qr/pub fn strftime_format\(/, 'strftime formatting is public');
like($lib, qr/pub fn house_offset_minutes\(/, 'house timezone offset is public');
like($lib, qr/pub fn parse_time_string\(/, 'SQLite time-string parsing is public');
like($lib, qr/date_time_strings_unixepoch_and_modifiers/, 'the date/time string and modifier test is pinned');
like($lib, qr/json_extract/, 'JSON1 extract is present');
like($lib, qr/pub fn aggregate_group_concat\(/, 'group_concat aggregate is public');
like($lib, qr/struct SqliteSum/, 'SQLite Kahan-Babuska-Neumaier summation is used for sum/total/avg');
like($lib, qr/fn kahan_step_int64\(/, 'large integers split on a 16384 boundary like SQLite');
like($lib, qr/fn aggregate_sum_matches_sqlite_kahan_babuska_neumaier/, 'the Kahan-Babuska-Neumaier sum test is pinned');

my $cargo = $ENV{'CARGO'} || '';
if (!length $cargo) {
	my $on_path = grep { -x "$_/cargo" } split /:/, ($ENV{'PATH'} || '');
	$cargo = $on_path ? 'cargo'
		: (-x "$ENV{'HOME'}/.cargo/bin/cargo" ? "$ENV{'HOME'}/.cargo/bin/cargo" : '');
}
SKIP: {
	skip 'no cargo toolchain on this machine', 2 unless length $cargo;
	my $out = `'$cargo' test --offline --manifest-path '$manifest' -p jawnql-functions 2>&1`;
	is($? >> 8, 0, 'cargo test --offline -p jawnql-functions passes') or diag($out);
	like($out, qr/test result: ok\. \d+ passed/, 'the functions crate unit tests passed');
}

# Non-UTF-8 TEXT byte-text Value (job 00001272).
like($lib, qr/RawText\(Vec<u8>\)/, 'the byte-text Value variant is declared');
like($lib, qr/Value::Text\(_\) \| Value::RawText\(_\) => 2/, 'RawText has TEXT rank');
like($lib, qr/Value::RawText\(bytes\) => Value::RawText\(bytes\.clone\(\)\)/, 'CAST AS TEXT keeps RawText bytes byte-exact');
like($lib, qr/fn raw_text_is_byte_exact_text_storage/, 'a crate test pins RawText typeof/rank/compare/length/cast');
like(slurp("$root/docs/jawnql-scorecard.md"), qr/non-UTF-8 TEXT byte-text Value \(job 00001272\)/, 'the scorecard records the RawText row');
like($lib, qr/fn scalar_max_and_min_pick_by_storage_class/, 'the scalar two-argument max/min test is pinned (job 00001293)');

done_testing();

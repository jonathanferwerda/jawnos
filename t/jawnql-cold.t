#!/usr/bin/perl
# tests-for: engine/crates/jawnql-cold/ engine/crates/jawnql-cold/src/lib.rs engine/crates/jawnql-cold/examples/measure.rs engine/crates/jawnql-exec/Cargo.toml engine/crates/jawnql-exec/src/lib.rs engine/crates/jawnql-exec/src/cold_scan.rs
# covers:    jawnql slice 8b (job 714, docs/jawnql.md decision 15) part 1:
#            columnar segments with dictionary/RLE/delta/bitpacked/plain
#            encodings chosen by measured size, null bitmaps, zone maps
#            with predicate pruning, column projection scans, the delta
#            overlay (updates/tombstones), segment bytes round-trip, and a
#            threshold/readiness-gated per-collection enablement registry,
#            the live registry enabling only the measured power_bucket and
#            window_events profiles,
#            plus the crate's unit tests.

use strict;
use warnings;

use Cwd qw(abs_path);
use FindBin;
use lib "$FindBin::Bin/lib", "t/lib";
use Test::More;

my $root = abs_path("$FindBin::Bin/..");
my $manifest = "$root/engine/Cargo.toml";
my $crate = "$root/engine/crates/jawnql-cold";

sub slurp {
	my ($path) = @_;
	open my $fh, '<', $path or die "read $path: $!\n";
	local $/;
	my $text = <$fh>;
	close $fh;
	return defined $text ? $text : '';
}

my $lib = slurp("$crate/src/lib.rs");
my $cold_scan = slurp("$root/engine/crates/jawnql-exec/src/cold_scan.rs");
my $cargo_toml = slurp("$crate/Cargo.toml");
like($cargo_toml, qr/^name = "jawnql-cold"$/m, 'the crate manifest names jawnql-cold');
like($lib, qr/pub struct ColumnarSegment/, 'columnar segment is public');
like($lib, qr/pub enum Encoding \{/, 'encoding registry is defined');
like($lib, qr/Dictionary,/, 'dictionary encoding is defined');
like($lib, qr/Rle,/, 'RLE encoding is defined');
like($lib, qr/Delta,/, 'delta encoding is defined');
like($lib, qr/BitPacked,/, 'bitpacked encoding is defined');
like($lib, qr/pub struct ZoneMap/, 'zone maps are public');
like($lib, qr/COLD_INVALID_ROW/, 'invalid-row stable code is carried');
like($lib, qr/COLD_CORRUPT_SEGMENT/, 'corrupt-segment stable code is carried');
like($lib, qr/pub fn to_bytes\(/, 'segment serialization is public');
like($lib, qr/pub fn from_bytes\(/, 'segment deserialization is public');
like($lib, qr/pub struct ColdTable/, 'delta-overlay table is public');
like($lib, qr/pub fn scan\(/, 'projection scan is public');
like($lib, qr/zone map/i, 'zone-map pruning is documented');
like($lib, qr/fn projection_decodes_only_requested_columns/, 'a crate test pins lazy column projection');
like($lib, qr/fn delta_overlay_updates_and_tombstones_without_rewrite/, 'a crate test pins the delta/tombstone overlay');
like($lib, qr/fn nulls_round_trip_and_zone_counts_and_predicate_prunes/, 'a crate test pins zone-map pruning');
like($lib, qr/pub struct ColdPolicy/, 'the cold policy is public');
like($lib, qr/pub enum ColdRecommendation/, 'measurement recommendations are public');
like($lib, qr/pub struct EnablementDecision/, 'enablement decisions are public');
like($lib, qr/pub struct ColdEnablement/, 'the per-collection enablement registry is public');
like($lib, qr/COLD_GATE_SQL_READ_PATH/, 'the SQL read-path gate is explicit');
like($lib, qr/COLD_COMPRESSION_FLOOR/, 'the compression-floor blocker has a stable code');
like($lib, qr/fn policy_thresholds_match_bench_recommendation/, 'a crate test pins bench threshold parity');
like($lib, qr/fn enablement_requires_every_readiness_gate/, 'a crate test pins all readiness gates');
like($lib, qr/fn registry_accepts_only_a_ready_candidate/, 'a crate test pins registry enablement');
like($lib, qr/fn power_bucket_measurement_remains_blocked_on_sql_read_path/, 'a crate test pins the measured next candidate and SQL gate');
like($cold_scan, qr/pub fn execute_over_cold\(/, 'the normal SQL executor can load cold tables');
like($cold_scan, qr/fn power_bucket_cold_rows_run_through_sql_parser_planner_and_executor/, 'a crate test pins the power_bucket SQL round-trip');
like($lib, qr/pub fn from_declared_type\(/, 'declared SQL/DataCatalog types map to cold kinds');
like($lib, qr/pub fn schema_from_declared\(/, 'typed cold schema construction is public');
like($lib, qr/pub fn append_batched\(/, 'batched segment sealing is public');
like($lib, qr/pub struct ColdWriter/, 'the buffered cold writer is public');
like($lib, qr/fn declared_types_map_to_cold_kinds/, 'a crate test pins the declared-type mapping');
like($lib, qr/fn cold_writer_batches_flushes_and_matches_plain_scan/, 'a crate test pins the writer batching/flush/overlay path');
like($lib, qr/pub const LIVE_COLD_COLLECTION: &str = "power_bucket";/, 'the live enablement names power_bucket');
like($lib, qr/pub const POWER_BUCKET_LIVE_PROFILE: CollectionProfile = CollectionProfile \{/, 'the measured live profile is a public constant');
like($lib, qr/pub const WINDOW_EVENTS_LIVE_COLLECTION: &str = "window_events";/, 'the second live enablement names window_events');
like($lib, qr/pub const WINDOW_EVENTS_LIVE_PROFILE: CollectionProfile = CollectionProfile \{/, 'the measured window_events live profile is a public constant');
like($lib, qr/pub fn live\(\) -> Self/, 'the live enablement registry constructor is public');
like($lib, qr/pub fn enabled\(&self, collection: &str\)/, 'the registry exposes the enabled record accessor');
like($lib, qr/fn live_registry_enables_only_the_measured_profiles/, 'a crate test pins the live registry contents');
like($lib, qr/fn live_profile_meets_the_policy_floor_and_minimum/, 'a crate test pins the live profile against the policy');
like($cold_scan, qr/fn window_events_cold_rows_run_through_sql_parser_planner_and_executor/, 'a crate test pins the window_events SQL round-trip');

# The reproducible cold profile (job 00000884): scripts/jawnql_bench.pl
# exports the append-only collections from a read-only copy, runs the crate
# measure example and prints jawnql-cold-profile/1.
my $bench = slurp("$root/scripts/jawnql_bench.pl");
my $scorecard = slurp("$root/docs/jawnql-scorecard.md");
my $doc = slurp("$root/docs/jawnql.md");
like($bench, qr/sub cold_profile\b/, 'the bench defines the cold columnar profile');
like($bench, qr/'cold-profile!' => /, 'the bench CLI exposes --cold-profile');
like($bench, qr/jawnql-cold-profile\/1/, 'the cold profile names its schema');
like($bench, qr/'--example', 'measure'/, 'the profile runs the crate measure example');
like($bench, qr/JQCOLDEXP1/, 'the exporter writes the JQCOLDEXP1 container');
like($bench, qr/\[redacted\]/, 'house identity/credential column names are redacted in the encoding detail');
like($scorecard, qr/jawnql-cold-profile\/1/, 'the scorecard records the reproducible cold profile');
like($scorecard, qr/4,083 rows/, 'the scorecard records the fresh power_bucket measurement');
like($scorecard, qr/24,158 rows/, 'the scorecard records the fresh window_events measurement');
like($scorecard, qr/WINDOW_EVENTS_LIVE_PROFILE/, 'the scorecard records the window_events live enablement');
like($doc, qr/ColdEnablement::live\(\)/, 'docs/jawnql.md records the live enablement increment');
like($doc, qr/WINDOW_EVENTS_LIVE_PROFILE/, 'docs/jawnql.md records the window_events live enablement');
like($scorecard, qr/\| 8b \| /, 'the scorecard auto block carries the slice 8b row');
like($doc, qr/--cold-profile/, 'docs/jawnql.md names the reproducible cold profile');

my $cargo = $ENV{'CARGO'} || '';
if (!length $cargo) {
	my $on_path = grep { -x "$_/cargo" } split /:/, ($ENV{'PATH'} || '');
	$cargo = $on_path ? 'cargo'
		: (-x "$ENV{'HOME'}/.cargo/bin/cargo" ? "$ENV{'HOME'}/.cargo/bin/cargo" : '');
}
SKIP: {
	skip 'no cargo toolchain on this machine', 2 unless length $cargo;
	my $out = `'$cargo' test --offline --manifest-path '$manifest' -p jawnql-cold -p jawnql-exec 2>&1`;
	is($? >> 8, 0, 'cargo test --offline -p jawnql-cold -p jawnql-exec passes') or diag($out);
	like($out, qr/test result: ok\. \d+ passed/, 'the cold and exec crate unit tests passed');
}
SKIP: {
	skip 'no cargo toolchain or DBD::SQLite on this machine', 7
		unless length $cargo && eval { require DBI; require DBD::SQLite; 1 };
	require File::Temp;
	require JSON::PP;
	my $dir = File::Temp::tempdir(CLEANUP => 1);
	my $db = "$dir/cold.tmp.db";
	my $dbh = DBI->connect("dbi:SQLite:dbname=$db", '', '', { RaiseError => 1, PrintError => 0, AutoCommit => 1 });
	$dbh->do('CREATE TABLE window_events (id INTEGER, app TEXT, event TEXT, ms REAL)');
	my $ins = $dbh->prepare('INSERT INTO window_events VALUES (?,?,?,?)');
	for my $i (1 .. 1200) { $ins->execute($i, 'app' . ($i % 3), 'focus', $i * 1.5) }
	$dbh->disconnect;
	my $out = `'$^X' '$root/scripts/jawnql_bench.pl' --db '$db' --cold-profile --cold-collections window_events --cold-rows 1200 --json 2>/dev/null`;
	is($? >> 8, 0, 'the cold profile exits 0') or diag($out);
	my $json = eval { JSON::PP->new->decode($out) };
	is(ref $json eq 'HASH' ? $json->{'schema'} : undef, 'jawnql-cold-profile/1', 'the profile prints its schema');
	is(ref $json eq 'HASH' ? $json->{'status'} : undef, 'ok', 'the profile measured the collection');
	my $c = ref $json eq 'HASH' ? $json->{'collections'}{'window_events'} : undef;
	is($c ? $c->{'rows'} : undef, 1200, 'the profile reports every exported row');
	ok($c && $c->{'cold_over_plain'} > 0 && $c->{'cold_over_plain'} < 1, 'the columnar segment is smaller than the plain payload');
	is($c ? $c->{'pruned_segments'} : undef, 0, 'the zone-map predicate prunes the segment with 0 decoded');
	is($c ? $c->{'recommendation'} : undef, 'enable_candidate', 'a large, well-compressing collection is an enable candidate');
}

done_testing();

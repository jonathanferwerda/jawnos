#!/usr/bin/perl
# tests-for: engine/crates/jawnql-planner/src/lowering.rs engine/crates/jawnql-planner/src/lib.rs engine/crates/jawnql-exec/src/planner.rs engine/crates/jawnql-exec/src/lib.rs engine/crates/jawnql-functions/src/json_doc.rs docs/jawnql.md
# covers: jawnql job 00001172 - comma-separated FROM cross joins, the correlated
#         table-valued json_each lateral source (key/value/type/atom/id/parent/
#         fullkey/path) and the house steps_daily view (comma FROM + json_each
#         + GROUP BY).

use strict;
use warnings;

use Cwd qw(abs_path);
use FindBin;
use lib "$FindBin::Bin/lib", "t/lib";
use Test::More;

my $root = abs_path("$FindBin::Bin/..");
my $manifest = "$root/engine/Cargo.toml";

sub slurp {
	my ($path) = @_;
	open my $fh, '<', $path or die "read $path: $!\n";
	local $/;
	my $text = <$fh>;
	close $fh;
	return defined $text ? $text : '';
}

my $lowering = slurp("$root/engine/crates/jawnql-planner/src/lowering.rs");
my $planner = slurp("$root/engine/crates/jawnql-planner/src/lib.rs");
my $exec_planner = slurp("$root/engine/crates/jawnql-exec/src/planner.rs");
my $exec = slurp("$root/engine/crates/jawnql-exec/src/lib.rs");
my $doc = slurp("$root/docs/jawnql.md");

like($planner, qr/    JsonEach \{/, 'the planner exposes a JsonEach plan node');
like($lowering, qr/fn comma_from_lowers_to_cross_join_and_json_each_lateral_source/,
	'a planner test pins comma FROM and json_each lowering');
like($lowering, qr/if name\.eq_ignore_ascii_case\("json_each"\)/,
	'json_each is lowered as a lateral table-valued source');
like($exec, qr/    JsonEach \{/, 'the executor carries a JsonEach plan node');
like($exec, qr/doc_to_sql\(&entry\.key\)/, 'json_each rows convert codec values to SQL values');
like($exec, qr/Err\(jawnql_functions::FuncError::InvalidJson\(_\)\) => continue/,
	'malformed JSON contributes no json_each rows');
like($exec_planner, qr/fn compile_json_each\(/, 'the executor compiler compiles JsonEach');
like($exec_planner, qr/fn steps_daily_view_runs_json_each_cross_join_and_group_by/,
	'a crate test pins the steps_daily view');
like($doc, qr/table-valued json_each|json_each lateral/i, 'docs/jawnql.md records the json_each increment');

my $cargo = $ENV{'CARGO'} || '';
if (!length $cargo) {
	my $on_path = grep { -x "$_/cargo" } split /:/, ($ENV{'PATH'} || '');
	$cargo = $on_path ? 'cargo'
		: (-x "$ENV{'HOME'}/.cargo/bin/cargo" ? "$ENV{'HOME'}/.cargo/bin/cargo" : '');
}
SKIP: {
	skip 'no cargo toolchain on this machine', 2 unless length $cargo;
	my $out = `'$cargo' test --offline --manifest-path '$manifest' -p jawnql-planner -p jawnql-exec 2>&1`;
	is($? >> 8, 0, 'cargo test --offline -p jawnql-planner -p jawnql-exec passes') or diag($out);
	like($out, qr/test result: ok\. \d+ passed/, 'the planner and exec crate unit tests passed');
}

done_testing();

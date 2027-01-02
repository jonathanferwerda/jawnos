# tests-for: lib/JawnOS/Domain/DataQuery.pm lib/JawnOS/Domain/DataCatalog.pm lib/JawnOS/Domain/Loader.pm
# covers:    the typed read engine: a validated plan (table/metric/column/filters/
#            range/group/order/limit) becomes a parameterized SELECT over a
#            catalogued table, with epoch/money/duration coercion from the
#            catalogue hints, a clamped limit, and the app_allow/visible_app row
#            gate. Unknown tables, columns, ops, keys and values are refused by
#            name, and a name the catalogue does not have refuses with the
#            catalogue's own valid tables/columns/metrics in a bounded line, so
#            a model corrects in one step. data_query_plan_refine moves only a
#            previous plan's range for a bare period follow-up. Also checks the
#            prompt block is compact and cached. Also checks the validated
#            plan lowers to the typed logical query IR (the same shapes the
#            engine SQL lowering and JawnOS::DB's corpus-subset parser build)
#            and that data_query_run routes that IR through a jawnql adapter
#            while keeping the SQLite SQL fallback behind the same seam.

use strict;
use warnings;
use utf8;

use FindBin;
use lib "$FindBin::Bin/../lib", "$FindBin::Bin/lib", "t/lib";
use Test::More;
use JSON::PP ();
use JawnOS::DB;
use JawnOSTest;

# --------------------------------------------------------------- the fixture
# A table of our own keeps the numbers independent of the house rows the
# harness copies in. The column names carry the catalogue hints the engine is
# meant to honour: timestamp is an epoch instant, duration is milliseconds,
# total is money, and app is the row-level gate.
&subs::db_query('drop table if exists dq_appointments');
&subs::db_query(<<'SQL');
create table dq_appointments (
	id integer primary key autoincrement,
	app text,
	timestamp text,
	stop_timestamp text,
	duration text,
	total text,
	type text,
	name text
)
SQL

my $day_ms = 86_400_000;
my $t0     = ts(2026, 1, 5, 12, 0, 0);
my @fixture = (
	{ app => 'alpha',  timestamp => $t0,             stop_timestamp => $t0 + 1000,         duration => 1000, total => 10, type => 'walk', name => 'a1' },
	{ app => 'alpha',  timestamp => $t0 + $day_ms,   stop_timestamp => $t0 + $day_ms + 2000, duration => 2000, total => 20, type => 'walk', name => 'a2' },
	{ app => 'beta',   timestamp => $t0 + 2*$day_ms, stop_timestamp => $t0 + 2*$day_ms + 3000, duration => 3000, total => 30, type => 'run',  name => 'b1' },
	# A stop before the start must clamp to zero, not subtract a negative span.
	{ app => 'secret', timestamp => $t0 + 3*$day_ms, stop_timestamp => $t0 + 3*$day_ms - 5000, duration => 4000, total => 40, type => 'walk', name => 's1' },
);
for my $row (@fixture) {
	&subs::db_query(
		'insert into dq_appointments (app, timestamp, stop_timestamp, duration, total, type, name) values (?, ?, ?, ?, ?, ?, ?)',
		@{$row}{qw(app timestamp stop_timestamp duration total type name)}
	);
}

# The catalogue caches the table list for the life of the process; drop the
# caches so it sees the table we just created.
{
	no warnings 'once';
	$subs::DATA_CATALOG_TABLES = undef;
	%subs::DATA_CATALOG_TABLE_SET = ();
	%subs::DATA_CATALOG_COLUMNS = ();
	%subs::DATA_CATALOG_TABLE = ();
}

# --------------------------------------------------------------- registration
ok( subs::provides('data_query_run'),    'data_query_run is in the domain map' );
ok( subs::provides('data_query_sql'),    'data_query_sql is in the domain map' );
ok( subs::provides('data_query_prompt_facts'), 'data_query_prompt_facts is in the domain map' );

# --------------------------------------------------------------- count / group
my $res = &subs::data_query_run({ table => 'dq_appointments', metric => 'count' });
is( $res->{'ok'}, 1, 'a count plan runs' );
is( $res->{'row_count'}, 1, 'an ungrouped count is one row' );
is_deeply( $res->{'columns'}, ['count'], 'the count column is named count' );
is( $res->{'rows'}[0]{'count'}, 4, 'it counts every row' );

$res = &subs::data_query_run({
	table => 'dq_appointments', metric => 'count', group => ['app'],
});
is( $res->{'ok'}, 1, 'a grouped count runs' );
is( $res->{'row_count'}, 3, 'one row per app' );
is_deeply( $res->{'columns'}, [ 'app', 'count' ], 'group columns come before the metric' );
my %by_app = map { $_->{'app'} => $_->{'count'} } @{ $res->{'rows'} };
is_deeply( \%by_app, { alpha => 2, beta => 1, secret => 1 }, 'the groups count correctly' );

# --------------------------------------------------------------- aggregates
$res = &subs::data_query_run({
	table => 'dq_appointments', metric => 'sum', column => 'duration',
});
is( $res->{'rows'}[0]{'sum_duration'}, 10_000, 'sum adds the duration column' );

$res = &subs::data_query_run({
	table => 'dq_appointments', metric => 'avg', column => 'duration',
});
cmp_ok( $res->{'rows'}[0]{'avg_duration'}, '==', 2500, 'avg averages the duration column' );

$res = &subs::data_query_run({
	table => 'dq_appointments', metric => 'max', column => 'total',
});
cmp_ok( $res->{'rows'}[0]{'max_total'}, '==', 40, 'max reads a money column' );

$res = &subs::data_query_run({
	table => 'dq_appointments', metric => 'sum', column => 'duration', group => ['type'],
});
is( $res->{'row_count'}, 2, 'a sum can group' );
is_deeply( $res->{'columns'}, [ 'type', 'sum_duration' ], 'the grouped sum names its alias' );

# --------------------------------------------------------------- duration metric
# The elapsed span is SUM(MAX(0, stop_timestamp - timestamp)), clamped at zero,
# and takes no column of its own.
$res = &subs::data_query_run({ table => 'dq_appointments', metric => 'duration' });
is( $res->{'ok'}, 1, 'the duration metric runs on a table with both stamps' );
is_deeply( $res->{'columns'}, ['duration_ms'], 'the duration alias is duration_ms' );
is( $res->{'rows'}[0]{'duration_ms'}, 6_000, 'the spans add up and a reversed pair clamps to zero' );

$res = &subs::data_query_run({
	table   => 'dq_appointments', metric => 'duration',
	filters => [ { column => 'app', op => '=', value => 'alpha' } ],
});
is( $res->{'rows'}[0]{'duration_ms'}, 3_000, 'duration honours an app filter' );

$res = &subs::data_query_run({
	table => 'dq_appointments', metric => 'duration',
	range => { column => 'timestamp', from => '2026-01-07', to => '2026-01-08' },
});
is( $res->{'rows'}[0]{'duration_ms'}, 3_000, 'duration honours a timestamp range' );

$res = &subs::data_query_run({
	table => 'dq_appointments', metric => 'duration', group => ['app'],
});
is( $res->{'row_count'}, 3, 'duration can group by app' );
is_deeply( $res->{'columns'}, [ 'app', 'duration_ms' ], 'a grouped duration names its alias after the group' );

$res = &subs::data_query_run({ table => 'dq_appointments', metric => 'duration', column => 'duration' });
ok( !$res->{'ok'}, 'duration refuses a column' );
like( $res->{'error'}, qr/duration.*column/, 'the refusal says duration takes no column' );

$res = &subs::data_query_run({
	table => 'dq_appointments', metric => 'duration',
	filters => [ { column => 'stop_timestamp', op => '>', value => '2026-01-01' } ],
});
ok( $res->{'ok'}, 'a stop_timestamp filter is accepted as an epoch value' );

# --------------------------------------------------------------- filters
my $count = sub {
	my ($filters) = @_;
	return &subs::data_query_run({
		table => 'dq_appointments', metric => 'count', filters => $filters,
	});
};
is( $count->([ { column => 'app', op => '=', value => 'alpha' } ])->{'rows'}[0]{'count'},
	2, '= filters a value' );
is( $count->([ { column => 'app', op => '!=', value => 'alpha' } ])->{'rows'}[0]{'count'},
	2, '!= filters a value' );
is( $count->([ { column => 'duration', op => '>=', value => 2000 } ])->{'rows'}[0]{'count'},
	3, '>= compares a duration number' );
is( $count->([ { column => 'duration', op => '<', value => 3000 } ])->{'rows'}[0]{'count'},
	2, '< compares a duration number' );
is( $count->([ { column => 'app', op => 'in', value => [ 'alpha', 'beta' ] } ])->{'rows'}[0]{'count'},
	3, 'in takes an array' );
is( $count->([ { column => 'name', op => 'like', value => 'a%' } ])->{'rows'}[0]{'count'},
	2, 'like matches a string' );
is( $count->([ { column => 'name', op => 'not_like', value => 'a%' } ])->{'rows'}[0]{'count'},
	2, 'not_like excludes a string' );

# A group of conditions is ANDed.
$res = &subs::data_query_run({
	table => 'dq_appointments', metric => 'count',
	filters => [
		{ column => 'app', op => '=', value => 'alpha' },
		{ column => 'duration', op => '>', value => 1000 },
	],
});
is( $res->{'rows'}[0]{'count'}, 1, 'filters combine with AND' );

# --------------------------------------------------------------- range + time
$res = &subs::data_query_run({
	table => 'dq_appointments', metric => 'count',
	range => { column => 'timestamp', from => '2026-01-06', to => '2026-01-07' },
});
is( $res->{'rows'}[0]{'count'}, 1, 'a date range is compared in epoch milliseconds' );

$res = &subs::data_query_run({
	table => 'dq_appointments', metric => 'count',
	range => { column => 'timestamp', from => '2026-01-06T00:00:00Z', to => '2026-01-08T00:00:00Z' },
});
is( $res->{'rows'}[0]{'count'}, 2, 'an ISO Z range is accepted' );

my $sql = &subs::data_query_sql({
	table => 'dq_appointments', metric => 'count',
	range => { column => 'timestamp', from => '2026-01-06', to => '2026-01-07' },
});
is( $sql->{'ok'}, 1, 'data_query_sql builds a statement' );
is( $sql->{'bind'}[0], ts(2026, 1, 6), 'a bare date becomes midnight UTC in ms' );
is( $sql->{'bind'}[1], ts(2026, 1, 7), 'the range end is converted too' );

my $seconds = int( ts(2026, 1, 6) / 1000 );
$sql = &subs::data_query_sql({
	table => 'dq_appointments', metric => 'count',
	range => { column => 'timestamp', from => $seconds },
});
is( $sql->{'bind'}[0], ts(2026, 1, 6), 'a 10-digit epoch is read as seconds' );

$sql = &subs::data_query_sql({
	table => 'dq_appointments', metric => 'count',
	range => { column => 'timestamp', from => ts(2026, 1, 6) },
});
is( $sql->{'bind'}[0], ts(2026, 1, 6), 'a 13-digit epoch is already milliseconds' );

$res = &subs::data_query_run({
	table => 'dq_appointments', metric => 'count',
	range => { column => 'timestamp', from => 'yesterday' },
});
ok( !$res->{'ok'}, 'an unreadable time is refused' );
like( $res->{'error'}, qr{dq_appointments\.timestamp .*epoch},
	'the time error names the column' );

$res = &subs::data_query_run({
	table => 'dq_appointments', metric => 'count',
	filters => [ { column => 'duration', op => '=', value => 'long' } ],
});
ok( !$res->{'ok'}, 'a non-numeric duration is refused' );
like( $res->{'error'}, qr{dq_appointments\.duration .*number},
	'the number error names the column' );

# --------------------------------------------------------------- order + limit
$res = &subs::data_query_run({
	table => 'dq_appointments', metric => 'rows',
	order => { column => 'duration', dir => 'desc' }, limit => 2,
});
is( $res->{'row_count'}, 2, 'limit caps the rows returned' );
ok( $res->{'truncated'}, 'truncated says another row existed' );
is_deeply( [ map { $_->{'name'} } @{ $res->{'rows'} } ], [ 's1', 'b1' ],
	'order desc sorts before the limit' );

$res = &subs::data_query_run({ table => 'dq_appointments', metric => 'rows' });
is( $res->{'row_count'}, 4, 'the default limit keeps every fixture row' );
ok( !$res->{'truncated'}, 'nothing was truncated' );
is( $res->{'provenance'}{'limit'}, 50, 'the provenance records the default limit' );

$sql = &subs::data_query_sql({ table => 'dq_appointments', metric => 'rows', limit => 999 });
is( $sql->{'bind'}[ -1 ], 201, 'a limit over the cap fetches the capped total plus one' );
$res = &subs::data_query_run({ table => 'dq_appointments', metric => 'rows', limit => 999 });
is( $res->{'provenance'}{'limit'}, 200, 'the provenance records the hard cap' );

# --------------------------------------------------------------- refusals
my @refused = (
	[ { table => 'no_such_table', metric => 'count' }, qr/unknown table 'no_such_table'/ ],
	[ { table => 'dq_appointments', metric => 'sum', column => 'no_such_column' },
		qr/unknown column 'no_such_column'/ ],
	[ { table => 'dq_appointments', metric => 'median' }, qr/unknown metric 'median'/ ],
	[ { table => 'dq_appointments', metric => 'count',
		filters => [ { column => 'app', op => 'regex', value => 'x' } ] },
		qr/unknown filter operator 'regex'/ ],
	[ { table => 'dq_appointments', metric => 'count', sql => 'drop table x' },
		qr/unknown plan key 'sql'/ ],
	[ { table => 'dq_appointments', metric => 'rows',
		order => { column => 'name', dir => 'sideways' } },
		qr/unknown order direction 'sideways'/ ],
	[ { table => 'dq_appointments', metric => 'rows',
		order => { column => 'no_such_column', dir => 'asc' } },
		qr/unknown order column 'no_such_column'/ ],
	[ { table => 'dq_appointments', metric => 'count',
		filters => [ { column => 'app', op => 'in', value => 'alpha' } ] },
		qr/'in' .* array/ ],
	[ { table => 'dq_appointments', metric => 'rows', group => ['app'] },
		qr/group needs a count/ ],
);
for my $case (@refused) {
	my ($plan, $pattern) = @$case;
	my $out = &subs::data_query_run($plan);
	ok( !$out->{'ok'}, 'a bad plan is refused' );
	like( $out->{'error'}, $pattern, "the refusal names the fault: $pattern" );
}

# --------------------------------------------------------------- named refusals
# An unknown name is a one-step correction, not a dead end: the refusal names the
# catalogue's own spelling for the valid tables, that table's columns, or the
# metrics, in a bounded line the model can read.
{
	my $out = &subs::data_query_run({ table => 'no_such_table', metric => 'count' });
	like( $out->{'error'}, qr/unknown table 'no_such_table'/, 'an unknown table is named' );
	like( $out->{'error'}, qr/valid tables: .*\bdq_appointments\b/,
		'and the valid tables are listed' );
	unlike( $out->{'error'}, qr/appointments_fts_(?:data|idx|content|docsize|config)\b/,
		'and FTS shadow tables stay out of the valid-tables list' );

	$out = &subs::data_query_run({
		table => 'dq_appointments', metric => 'sum', column => 'no_such_column',
	});
	like( $out->{'error'}, qr/unknown column 'no_such_column' on table 'dq_appointments'/,
		'an unknown column is named with its table' );
	like( $out->{'error'}, qr/valid columns: .*\btimestamp\b.*\btotal\b/,
		'and that table\'s valid columns are listed' );

	$out = &subs::data_query_run({ table => 'dq_appointments', metric => 'median' });
	like( $out->{'error'}, qr/unknown metric 'median'/, 'an unknown metric is named' );
	like( $out->{'error'}, qr/valid metrics: .*\bcount\b.*\brows\b.*\bsum\b/,
		'and the valid metrics are listed' );

	$out = &subs::data_query_run({ table => 'dq_appointments', metric => 'sum' });
	like( $out->{'error'}, qr/metric 'sum' needs a column/, 'a column metric says it needs a column' );
	like( $out->{'error'}, qr/valid columns: .*\btotal\b/, 'and which columns it may name' );

	ok( length($out->{'error'}) <= 700, 'a refusal stays bounded' );

	# The list is cut, not dumped, when the schema is larger than the line.
	my $long = &subs::_data_query_brief_list([ map { "col$_" } 1 .. 40 ], 24);
	like( $long, qr/\(and 16 more\)/, 'a long list says how many names it cut' );
}

# --------------------------------------------------------------- plan refining
# A bare period follow-up moves only the range of the plan the previous turn
# ran; the table, metric, filters, grouping and order survive, and an unknown
# extra key never rides along.
{
	my $previous = {
		table   => 'dq_appointments',
		metric  => 'sum',
		column  => 'total',
		filters => [ { column => 'app', op => '=', value => 'alpha' } ],
		group   => ['app'],
		range   => { column => 'timestamp', from => '2026-01-01', to => '2026-01-31' },
		order   => { column => 'total', dir => 'desc' },
		limit   => 10,
		model   => 'a plan is not an action',
	};
	my $refined = &subs::data_query_plan_refine($previous, {
		from => '2026-02-01', to => '2026-02-28',
	});
	ok( ref $refined eq 'HASH', 'a period follow-up refines the previous plan' );
	isnt( $refined, $previous, 'the refined plan is a new hash' );
	is( $refined->{'table'}, 'dq_appointments', 'the table survives' );
	is( $refined->{'metric'}, 'sum', 'the metric survives' );
	is( $refined->{'column'}, 'total', 'the column survives' );
	is_deeply( $refined->{'filters'}, $previous->{'filters'}, 'the filters survive' );
	is_deeply( $refined->{'group'}, ['app'], 'the grouping survives' );
	is_deeply( $refined->{'order'}, { column => 'total', dir => 'desc' }, 'the order survives' );
	is( $refined->{'limit'}, 10, 'the limit survives' );
	ok( !exists $refined->{'model'}, 'a key outside the plan is not carried' );
	is_deeply( $refined->{'range'},
		{ column => 'timestamp', from => '2026-02-01', to => '2026-02-28' },
		'only the range moves, on the previous plan\'s own column' );

	# A plan with no range yet lands on the table's epoch-millisecond column.
	$refined = &subs::data_query_plan_refine(
		{ table => 'dq_appointments', metric => 'count' },
		{ from => '1796000000', to => '1797000000' },
	);
	is_deeply( $refined->{'range'},
		{ column => 'timestamp', from => '1796000000', to => '1797000000' },
		'a plan with no range gains one on the table\'s timestamp' );

	ok( !defined &subs::data_query_plan_refine(
			{ table => 'no_such_table', metric => 'count' },
			{ from => '2026-02-01', to => '2026-02-28' },
		), 'an unknown table cannot be refined' );
	ok( !defined &subs::data_query_plan_refine(
			{ table => 'dq_appointments', metric => 'count' },
			{ from => '', to => '2026-02-28' },
		), 'a missing bound cannot be refined' );
}

# --------------------------------------------------------------- privacy gate
$res = &subs::data_query_run(
	{ table => 'dq_appointments', metric => 'rows' },
	app_allow => [ 'alpha', 'beta' ],
);
is( $res->{'row_count'}, 3, 'app_allow keeps only the visible apps' );
ok( ( !grep { $_->{'app'} eq 'secret' } @{ $res->{'rows'} } ),
	'the SQL-level app filter hides the secret app' );

$res = &subs::data_query_run(
	{ table => 'dq_appointments', metric => 'rows' },
	visible_app => sub { $_[0] ne 'secret' },
);
is( $res->{'row_count'}, 3, 'visible_app drops a row after the read' );
ok( ( !grep { $_->{'app'} eq 'secret' } @{ $res->{'rows'} } ),
	'the post-read gate hides the secret app' );

$res = &subs::data_query_run(
	{ table => 'dq_appointments', metric => 'count', group => ['app'] },
	visible_app => sub { $_[0] eq 'alpha' },
);
is( $res->{'row_count'}, 1, 'visible_app filters grouped results too' );
is( $res->{'rows'}[0]{'app'}, 'alpha', 'only the visible group survives' );
is( $res->{'rows'}[0]{'count'}, 2, 'the surviving count is intact' );
is( $res->{'provenance'}{'dropped'}, 2, 'the provenance records the dropped groups' );

$res = &subs::data_query_run(
	{ table => 'dq_appointments', metric => 'count' },
	app_allow => [],
);
is( $res->{'rows'}[0]{'count'}, 0, 'an empty allowlist reads nothing, not everything' );

# --------------------------------------------------------------- prompt facts
my $facts = &subs::data_query_prompt_facts();
ok( defined $facts && length $facts, 'prompt facts are a non-empty string' );
cmp_ok( length($facts), '<', 2048, 'prompt facts stay under 2 KB' );
like( $facts, qr/metric/, 'the block describes the plan' );
like( $facts, qr/appointments/, 'the block names the main tables' );
like( $facts, qr/epoch ms/, 'the block carries the time hint' );
is( &subs::data_query_prompt_facts(), $facts, 'the prompt facts are cached per process' );

# --------------------------------------------------------------- JSON1 / path expressions
ok( subs::provides('data_query_json_path'), 'data_query_json_path is in the domain map' );
ok( subs::provides('data_query_json_extract_sql'), 'data_query_json_extract_sql is in the domain map' );
ok( subs::provides('data_query_json_type_sql'), 'data_query_json_type_sql is in the domain map' );
ok( subs::provides('data_query_json_valid_sql'), 'data_query_json_valid_sql is in the domain map' );
ok( subs::provides('data_query_json_each_sql'), 'data_query_json_each_sql is in the domain map' );
ok( subs::provides('data_query_json_object_sql'), 'data_query_json_object_sql is in the domain map' );
ok( subs::provides('data_query_json_array_sql'), 'data_query_json_array_sql is in the domain map' );

is( &subs::data_query_json_path('a.b[0]')->{'path'}, '$.a.b[0]', 'a bare path normalizes with a $ root' );
is( &subs::data_query_json_path('$.a.b[0]')->{'path'}, '$.a.b[0]', 'a $ path stays as written' );
is( &subs::data_query_json_path('$."a.b"')->{'path'}, '$."a.b"', 'a dotted quoted key stays quoted' );
is( &subs::data_query_json_path('$["a.b"]')->{'path'}, '$."a.b"', 'a bracket-quoted key becomes the SQLite quoted form' );
is( &subs::data_query_json_path(q{$.'a.b'})->{'path'}, '$."a.b"', 'a single-quoted key normalizes too' );
is( &subs::data_query_json_path('$')->{'path'}, '$', 'the root path is $' );
ok( !&subs::data_query_json_path('$.a.')->{'ok'}, 'a trailing dot is refused' );
ok( !&subs::data_query_json_path('$[x]')->{'ok'}, 'a bad array index is refused' );
ok( !&subs::data_query_json_path('$..b')->{'ok'}, 'an empty key is refused' );
ok( !&subs::data_query_json_path('')->{'ok'}, 'an empty path is refused' );

is( &subs::data_query_json_extract_sql('doc', '$.a.b[0]')->{'sql'}, q{json_extract("doc", '$.a.b[0]')}, 'json_extract expression' );
is( &subs::data_query_json_extract_sql('d.doc', 'a', text => 1)->{'sql'}, q{("d"."doc" ->> '$.a')}, 'the text form uses ->>' );
is( &subs::data_query_json_extract_sql('doc', 'a', json => 1)->{'sql'}, q{("doc" -> '$.a')}, 'the json form uses ->' );
ok( !&subs::data_query_json_extract_sql('doc;drop', 'a')->{'ok'}, 'an invalid column identifier is refused' );
ok( !&subs::data_query_json_extract_sql('doc', 'a', text => 1, json => 1)->{'ok'}, 'text and json together are refused' );
ok( !&subs::data_query_json_extract_sql('doc', 'a', bogus => 1)->{'ok'}, 'an unknown option is refused' );
is( &subs::data_query_json_type_sql('doc', '$.a')->{'sql'}, q{json_type("doc", '$.a')}, 'json_type with a path' );
is( &subs::data_query_json_type_sql('doc')->{'sql'}, q{json_type("doc")}, 'json_type of the whole value' );
is( &subs::data_query_json_valid_sql('doc')->{'sql'}, q{json_valid("doc")}, 'json_valid expression' );
is( &subs::data_query_json_each_sql('doc', '$.a', alias => 'e')->{'sql'}, q{json_each("doc", '$.a') AS "e"}, 'json_each table source with alias' );
is( &subs::data_query_json_each_sql('doc')->{'sql'}, q{json_each("doc")}, 'json_each over the whole column' );
ok( !&subs::data_query_json_each_sql('doc', '$.a', alias => 'e x')->{'ok'}, 'a bad json_each alias is refused' );

my $obj = &subs::data_query_json_object_sql( [ 'a', 1 ], [ 'b', 'x' ] );
is( $obj->{'sql'}, q{json_object('a', ?, 'b', ?)}, 'json_object binds its values' );
is_deeply( $obj->{'bind'}, [ 1, 'x' ], 'json_object bind values' );
ok( !&subs::data_query_json_object_sql( ['only'] )->{'ok'}, 'a json_object pair must be [key, value]' );
my $arr = &subs::data_query_json_array_sql( 1, 'two', undef );
is( $arr->{'sql'}, q{json_array(?, ?, ?)}, 'json_array binds its values' );
is_deeply( $arr->{'bind'}, [ 1, 'two', undef ], 'json_array bind values' );

# Run the generated SQL against a live SQLite fixture row to check semantics.
&subs::db_query('drop table if exists dq_documents');
&subs::db_query('create table dq_documents (id integer primary key, doc text)');
&subs::db_query('insert into dq_documents (doc) values (?)', '{"a":{"b":[10,20]},"flag":true,"k":"x"}');
my $extract = &subs::data_query_json_extract_sql('doc', '$.a.b[1]');
my $hit = &subs::db_query('SELECT ' . $extract->{'sql'} . ' AS v FROM dq_documents', @{ $extract->{'bind'} })->hashes;
is( $hit->[0]{'v'}, 20, 'the json_extract expression reads a path from live SQLite' );
my $text = &subs::data_query_json_extract_sql('doc', '$.k', text => 1);
my $text_hit = &subs::db_query('SELECT ' . $text->{'sql'} . ' AS v FROM dq_documents', @{ $text->{'bind'} })->hash;
is( $text_hit->{'v'}, 'x', 'the ->> text form reads a string' );
my $each = &subs::data_query_json_each_sql('doc', '$.a.b');
my $rows = &subs::db_query('SELECT e.value AS v FROM dq_documents d, ' . $each->{'sql'} . ' e ORDER BY e.key')->hashes;
is_deeply( [ map { $_->{'v'} } @$rows ], [ 10, 20 ], 'the json_each source streams array elements' );
my $object = &subs::data_query_json_object_sql( [ 'n', 'seven' ] );
my $built = &subs::db_query('SELECT ' . $object->{'sql'} . ' AS v', @{ $object->{'bind'} })->hash;
is( $built->{'v'}, '{"n":"seven"}', 'json_object builds a JSON object' );

# --------------------------------------------------------------- JDoc document coercion
# A native DOCUMENT reaches Perl as canonical JDoc v1 bytes (decision 22);
# legacy JSON columns carry JSON text. The coercion helpers recognise both and
# return perl data or the JSON text edge.
ok( subs::provides('data_query_is_jdoc'), 'data_query_is_jdoc is in the domain map' );
ok( subs::provides('data_query_document_value'), 'data_query_document_value is in the domain map' );
ok( subs::provides('data_query_document_json'), 'data_query_document_json is in the domain map' );

my $vectors_path = root() . '/t/fixtures/jawnql-jdoc-vectors.json';
my $vectors_text = do {
	open my $fh, '<', $vectors_path or die "read $vectors_path: $!";
	local $/;
	<$fh>;
};
my $vectors = JSON::PP->new->utf8->decode($vectors_text);
my @vectors = @{ $vectors->{'vectors'} || [] };
cmp_ok( scalar @vectors, '>=', 4, 'the JDoc vector fixture is readable' );
for my $vec (@vectors) {
	my $bytes = pack('H*', $vec->{'hex'});
	is( &subs::data_query_is_jdoc($bytes), 1, "$vec->{'name'}: the JDoc header is recognized" );
	my $value = &subs::data_query_document_value($bytes);
	is( $value->{'ok'}, 1, "$vec->{'name'}: a JDoc document decodes" );
	is( $value->{'kind'}, 'jdoc', "$vec->{'name'}: the decoded kind is jdoc" );
	is( &subs::data_query_document_json($bytes)->{'json'}, $vec->{'json'},
		"$vec->{'name'}: JDoc coerces to the canonical JSON text edge" );
}

ok( !&subs::data_query_is_jdoc('{"a":1}'), 'JSON text is not a native JDoc' );
my $json_doc = &subs::data_query_document_json(q({"b": 1, "a": [2]}));
is( $json_doc->{'kind'}, 'json', 'JSON text is classified as json' );
is( $json_doc->{'json'}, '{"a":[2],"b":1}', 'JSON text is coerced to canonical JSON text' );
my $perl_doc = &subs::data_query_document_json({ b => 1, a => [ 2 ] });
is( $perl_doc->{'kind'}, 'perl', 'a Perl hash is classified as perl' );
is( $perl_doc->{'json'}, '{"a":[2],"b":1}', 'a Perl hash coerces to canonical JSON text' );
is( &subs::data_query_document_json(undef)->{'json'}, 'null', 'undef coerces to JSON null' );
ok( !&subs::data_query_document_json('{bad')->{'ok'}, 'invalid JSON text is refused' );

# A damaged header is not JDoc; an off-page value needs the document store.
my $broken = 'JD' . "\x02" . substr(pack('H*', $vectors[0]->{'hex'}), 3);
ok( !&subs::data_query_is_jdoc($broken), 'an unsupported JDoc version is not recognized' );
my $offpage = 'JD' . "\x01\x01" . pack('V', 41) . pack('V', 36) . ("\0" x 24) . "\x86" . pack('V', 0);
is( &subs::data_query_is_jdoc($offpage), 1, 'an off-page JDoc header is recognized' );
like( &subs::data_query_document_value($offpage)->{'error'}, qr/off-page/,
	'an off-page JDoc value is refused without a document store' );

# A DOCUMENT-declared SQLite column still stores JSON text and reads through JSON1.
&subs::db_query('drop table if exists dq_document_col');
&subs::db_query('create table dq_document_col (id integer primary key, doc DOCUMENT)');
&subs::db_query('insert into dq_document_col (doc) values (?)', '{"a":{"b":[10,20]}}');
my $doc_extract = &subs::data_query_json_extract_sql('doc', 'a.b[0]');
my $doc_hit = &subs::db_query('SELECT ' . $doc_extract->{'sql'} . ' AS v FROM dq_document_col')->hash;
is( $doc_hit->{'v'}, 10, 'JSON1 reads a DOCUMENT-declared column on live SQLite' );

# --------------------------------------------------------------- IR lowering
# The same validated plan lowers to the typed logical query IR the engine's
# SQL lowering and JawnOS::DB's corpus-subset parser build. The SQLite engine
# keeps the SQL path above; the jawnql engine runs this IR through the adapter.
{
	my $b = &subs::_data_query_build(
		{ table => 'dq_appointments', metric => 'count' }, {});
	is( $b->{'ir'}{'plan'}, 'limit', 'count lowers to an outer limit plan' );
	is( $b->{'ir'}{'limit'}, 51, 'the IR fetches one past the default limit' );
	is( $b->{'ir'}{'offset'}, 0, 'the IR offset is zero' );
	my $project = $b->{'ir'}{'input'};
	is( $project->{'plan'}, 'project', 'under the limit is the project node' );
	my @cols = @{ $project->{'columns'} };
	is( scalar @cols, 1, 'the project names one count column' );
	is( $cols[0]{'type'}, 'aggregate', 'the projected column is an aggregate expression' );
	is( $cols[0]{'kind'}, 'Count', 'the aggregate kind is Count' );
	is( $cols[0]{'expr'}{'type'}, 'literal', 'count(*) counts a constant per row' );
	is( $cols[0]{'expr'}{'value'}, 1, 'the constant is 1' );
	my $aggregate = $project->{'input'};
	is( $aggregate->{'plan'}, 'aggregate', 'the aggregate sits under the project' );
	is_deeply( $aggregate->{'group_by'}, [], 'an ungrouped count has no group keys' );
	is_deeply( $aggregate->{'input'}, { plan => 'scan', table => 'dq_appointments', columns => [] },
		'and scans the needed table with every column' );
	is_deeply( $b->{'ir_columns'}, ['count'], 'the IR result column is named count' );
}

# A grouped sum carries the group column and the aggregate in both the
# Aggregate node and the Project, with the output names in order.
{
	my $b = &subs::_data_query_build({
		table => 'dq_appointments', metric => 'sum', column => 'total', group => ['app'],
	}, {});
	my $project = $b->{'ir'}{'input'};
	my $aggregate = $project->{'input'};
	is( $aggregate->{'plan'}, 'aggregate', 'a grouped sum lowers to an Aggregate node' );
	is_deeply( $aggregate->{'group_by'}, [ { type => 'column', name => 'app' } ], 'the group column is in the IR' );
	is_deeply( $aggregate->{'aggs'}, [ { type => 'aggregate', kind => 'Sum', expr => { type => 'column', name => 'total' } } ],
		'the aggregate reads the column' );
	is_deeply( $project->{'columns'}, [
		{ type => 'column', name => 'app' },
		{ type => 'aggregate', kind => 'Sum', expr => { type => 'column', name => 'total' } },
	], 'the project lists the group column then the metric' );
	is_deeply( $b->{'ir_columns'}, [ 'app', 'sum_total' ], 'the output names are app then the alias' );
}

# The duration metric lowers to SUM(MAX(0, stop_timestamp - timestamp)).
{
	my $b = &subs::_data_query_build({ table => 'dq_appointments', metric => 'duration' }, {});
	my $expr = $b->{'ir'}{'input'}{'columns'}[0];
	is_deeply( $expr, {
		type => 'aggregate', kind => 'Sum',
		expr => {
			type => 'function', name => 'max', distinct => 0,
			args => [
				{ type => 'literal', value => 0 },
				{
					type  => 'binary', op => 'Sub',
					left  => { type => 'column', name => 'stop_timestamp' },
					right => { type => 'column', name => 'timestamp' },
				},
			],
		},
	}, 'the duration metric is Sum of scalar max(0, stop - start)' );
	is_deeply( $b->{'ir_columns'}, ['duration_ms'], 'the duration output column is duration_ms' );
}

# Filters, range, order and limit lower to the same predicate tree.
{
	my $b = &subs::_data_query_build({
		table => 'dq_appointments', metric => 'rows',
		filters => [
			{ column => 'app', op => '=', value => 'alpha' },
			{ column => 'name', op => 'not_like', value => 'x%' },
			{ column => 'type', op => 'in', value => [ 'walk', 'run' ] },
		],
		range => { column => 'timestamp', from => '2026-01-06', to => '2026-01-08' },
		order => { column => 'timestamp', dir => 'desc' },
		limit => 2,
	}, {});
	is( $b->{'ir'}{'plan'}, 'limit', 'a filtered read lowers to limit' );
	is( $b->{'ir'}{'limit'}, 3, 'the IR limit is the caller limit plus one' );
	is( $b->{'ir'}{'input'}{'plan'}, 'order', 'order wraps the filtered read' );
	is_deeply( $b->{'ir'}{'input'}{'keys'},
		[ { expr => { type => 'column', name => 'timestamp' }, desc => 1 } ],
		'the order key keeps the direction as desc' );
	my $filter = $b->{'ir'}{'input'}{'input'};
	is( $filter->{'plan'}, 'filter', 'the predicate is a Filter node' );
	my $pred = $filter->{'predicate'};
	is( $pred->{'op'}, 'And', 'the predicates combine with And' );
	my $text = JSON::PP->new->canonical->encode($pred);
	like( $text, qr/"op":"Eq"/, 'an = filter lowers to Eq' );
	like( $text, qr/"name":"app"/, 'the filter names its column' );
	like( $text, qr/"value":"alpha"/, 'the filter carries its literal' );
	like( $text, qr/"op":"Not"/, 'not_like lowers to Not' );
	like( $text, qr/"op":"Like"/, 'not_like wraps a Like' );
	like( $text, qr/"op":"Or"/, 'in lowers to an Or of Eq' );
	like( $text, qr/"op":"Ge"/, 'the range start lowers to Ge' );
	like( $text, qr/"op":"Le"/, 'the range end lowers to Le' );
	like( $text, qr/"value":\d{13}/, 'the range date is coerced to epoch ms' );
	is_deeply( $b->{'ir_columns'}, [ map { $_->{'name'} } @{ &subs::data_catalog_table('dq_appointments')->{'columns'} } ],
		'a rows read projects every catalogued column' );
}

# An app_allow row gate lowers to an Or of app Eq; an empty one reads nothing.
{
	my $b = &subs::_data_query_build(
		{ table => 'dq_appointments', metric => 'count' }, { app_allow => [ 'alpha', 'beta' ] });
	my $pred;
	my $node = $b->{'ir'};
	while ( ref $node eq 'HASH' ) {
		if ( ($node->{'plan'} // '') eq 'filter' ) { $pred = $node->{'predicate'}; last }
		$node = $node->{'input'};
	}
	is( $pred->{'op'}, 'Or', 'app_allow lowers to an Or of app Eq' );
	is_deeply( $pred->{'left'},
		{ type => 'binary', op => 'Eq', left => { type => 'column', name => 'app' }, right => { type => 'literal', value => 'alpha' } },
		'the first allowed app is an Eq literal' );
	my $empty = &subs::_data_query_build(
		{ table => 'dq_appointments', metric => 'count' }, { app_allow => [] });
	my $epred;
	$node = $empty->{'ir'};
	while ( ref $node eq 'HASH' ) {
		if ( ($node->{'plan'} // '') eq 'filter' ) { $epred = $node->{'predicate'}; last }
		$node = $node->{'input'};
	}
	is_deeply( $epred,
		{ type => 'binary', op => 'Eq', left => { type => 'literal', value => 1 }, right => { type => 'literal', value => 0 } },
		'an empty allowlist lowers to 1 = 0' );
}

# --------------------------------------------------------------- jawnql IR execution
# On the jawnql engine data_query_run hands the lowered IR plan to the adapter's
# IR executor instead of parsing generated SQL; the SQLite engine keeps the SQL.
{
	package DQIRBackend;
	sub new { return bless { calls => [], next => [] }, shift }
	sub push_result { my ($s, $r) = @_; push @{ $s->{next} }, $r; return $s }
	sub run_ir { my ($s, $plan) = @_; push @{ $s->{calls} }, $plan; return shift(@{ $s->{next} }) || { rows => [] } }
	sub calls { return @{ $_[0]{calls} } }
}
{
	my $backend = DQIRBackend->new;
	$backend->push_result( { columns => ['count'], rows => [ [ 4 ] ] } );
	my $jdb = JawnOS::DB->new( engine => 'jawnql', backend => $backend );
	my $res = &subs::data_query_run(
		{ table => 'dq_appointments', metric => 'count' }, db => $jdb );
	is( $res->{'ok'}, 1, 'the plan runs through the jawnql adapter IR path' );
	is( $res->{'rows'}[0]{'count'}, 4, 'the IR result rows come back in the same shape' );
	is( $res->{'provenance'}{'engine'}, 'jawnql', 'provenance records the jawnql engine' );
	my @calls = $backend->calls;
	is( scalar @calls, 1, 'the backend ran exactly one IR plan' );
	is( $calls[0]{'plan'}, 'limit', 'the backend received the lowered IR plan, not SQL' );
	is( $calls[0]{'input'}{'input'}{'plan'}, 'aggregate', 'the IR carries the aggregate node' );

	$backend->push_result( { columns => [ 'app', 'count' ], rows => [ [ 'alpha', 2 ], [ 'beta', 1 ] ] } );
	my $grouped = &subs::data_query_run(
		{ table => 'dq_appointments', metric => 'count', group => ['app'] }, db => $jdb );
	is( $grouped->{'row_count'}, 2, 'a grouped IR plan returns its rows' );
	is_deeply( [ map { $_->{'app'} } @{ $grouped->{'rows'} } ], [ 'alpha', 'beta' ],
		'the IR path fills the output columns from the plan aliases' );
	is( $grouped->{'provenance'}{'engine'}, 'jawnql', 'the grouped read is on jawnql too' );
}

# The default SQLite adapter keeps the SQL fallback behind the same seam.
{
	my $sqlite = &subs::data_query_run(
		{ table => 'dq_appointments', metric => 'count', group => ['app'] } );
	is( $sqlite->{'provenance'}{'engine'}, 'sqlite', 'the default adapter keeps the SQLite SQL fallback' );
	is( $sqlite->{'rows'}[0]{'app'}, 'alpha', 'the SQLite fallback still returns rows' );
}

done_testing();

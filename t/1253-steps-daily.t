# tests-for: database/schema.sql lib/JawnOS/Domain/DataCatalog.pm lib/JawnOS/Domain/DataQuery.pm lib/JawnOS/Domain/Migrations.pm perl/help.pl
# covers:    The typed path for a steps question. The readings live inside
#           appointments.measures (JSON), which no column sum can total, so
#           database/schema.sql declares two read-only views: steps_daily is one
#           house-zone day per owning app (day, app, steps, readings), and
#           steps_daily_house is one row per day for the whole house, so the
#           unscoped mean stays a mean of day totals. A fixture database proves
#           the view statements execute, the catalogue exposes them, a non-JSON
#           or out-of-window reading never breaks or skews the read, the
#           whole-house mean is exact when two apps share a day, an activity
#           filters to its owning app, and the migration drops the old day-only
#           view before recreating it. With the views absent the planner invents
#           nothing and the engine refuses by name with the catalogue's valid
#           tables.

use strict;
use warnings;
use utf8;

use FindBin;
use lib "$FindBin::Bin/lib", "t/lib", "$FindBin::Bin/../lib";
use Test::More;
use Time::Local qw(timegm);

use JawnOSTest;

require './perl/help.pl';

my $hour_ms = 3600 * 1000;
my $day_ms  = 24 * $hour_ms;

# The schema's own statements are the source of the views: read them, never
# restate them, so a change to database/schema.sql cannot drift from this test.
my $schema = do {
	open(my $fh, '<', root() . '/database/schema.sql') or die "schema.sql: $!";
	local $/;
	<$fh>;
};

sub schema_view {
	my ($name) = @_;
	my ($statement) = grep {
		/\bcreate\s+view\s+(?:if\s+not\s+exists\s+)?\Q$name\E\b/i
	} split /;[ \t]*\n/, $schema;
	return $statement;
}

my $steps_view = schema_view('steps_daily');
my $house_view = schema_view('steps_daily_house');
ok(defined $steps_view && length $steps_view, 'schema.sql declares the steps_daily view');
ok(defined $house_view && length $house_view, 'schema.sql declares the whole-house steps view');
like($schema, qr/drop\s+view\s+if\s+exists\s+steps_daily\s*;/i,
	'schema.sql drops the old day-only view before recreating it');

# A view definition change must reach an existing database: the migration drops
# the old view (a view holds no rows, so nothing is lost) before the create, or
# `create view if not exists` would silently keep the old shape.
my $migration = do {
	open(my $fh, '<', root() . '/lib/JawnOS/Domain/Migrations.pm') or die "Migrations.pm: $!";
	local $/;
	<$fh>;
};
my $drop_at = index(lc $migration, 'drop view if exists steps_daily');
my $create_at = index(lc $migration, 'create view steps_daily as');
ok($drop_at >= 0, 'the migration drops steps_daily');
ok($create_at > $drop_at, 'and recreates it after the drop');
like($migration, qr/drop view if exists steps_daily_house/i,
	'the migration drops the whole-house view too, in dependency order');

sub clear_catalog {
	no warnings 'once';
	$subs::DATA_CATALOG_TABLES = undef;
	%subs::DATA_CATALOG_TABLE_SET = ();
	%subs::DATA_CATALOG_COLUMNS = ();
	%subs::DATA_CATALOG_TABLE = ();
}

# --------------------------------------------------------------- absent views
# An older install that has not run the migration has no view. The planner must
# not invent a source, and the engine's refusal names the catalogue instead.
&subs::db_query('drop view if exists steps_daily_house');
&subs::db_query('drop view if exists steps_daily');
&subs::db_query('delete from appointments where app like ?', 'steps-%');
&clear_catalog();

is( help::data_plan_question('how many steps on average do I record a day?'), undef,
	'without the views a steps question is not planned into an invented table' );
is( help::data_plan_question('average steps for my walk'), undef,
	'without the views an activity question is not planned either' );

my $refused = &subs::data_query_run({ table => 'steps_daily', metric => 'avg', column => 'steps' });
is( $refused->{'ok'}, 0, 'a plan naming the absent view is refused' );
like( $refused->{'error'}, qr/unknown table 'steps_daily'/, 'the refusal names the unknown table' );
like( $refused->{'error'}, qr/valid tables: .*\bappointments\b/,
	'and lists the catalogue names a model can correct with' );

# --------------------------------------------------------------- the views
my $made = eval { &subs::db_query($steps_view); 1 };
ok( $made, 'the schema statement creates the per-app view' ) or diag($@);
$made = eval { &subs::db_query($house_view); 1 };
ok( $made, 'the schema statement creates the whole-house view' ) or diag($@);
&clear_catalog();

ok( (grep { $_ eq 'steps_daily' } @{ &subs::data_catalog_tables() }),
	'the catalogue lists the per-app view beside the tables' );
ok( (grep { $_ eq 'steps_daily_house' } @{ &subs::data_catalog_tables() }),
	'and the whole-house view' );
my $spec = &subs::data_catalog_table('steps_daily');
is( ref $spec, 'HASH', 'the catalogue describes the per-app view' );
my %columns = map { $_->{'name'} => 1 } @{ $spec->{'columns'} || [] };
ok( $columns{'day'} && $columns{'app'} && $columns{'steps'},
	'the per-app view carries day, app and steps' );
my $house_spec = &subs::data_catalog_table('steps_daily_house');
is( ref $house_spec, 'HASH', 'the catalogue describes the whole-house view' );
my %house_columns = map { $_->{'name'} => 1 } @{ $house_spec->{'columns'} || [] };
ok( $house_columns{'day'} && $house_columns{'steps'} && !$house_columns{'app'},
	'the whole-house view carries day and steps, not an owner' );

# --------------------------------------------------------------- fixture rows
# Three days of readings: 1000, 2000 and 3000 steps, so the mean is 2000. One
# reading uses `timestamp`, one `ts`, one neither (the row's own timestamp must
# count); a speed reading carries no steps; one row is not JSON at all; and two
# steps readings sit outside the plausible window (1990, 2101) and must not
# skew the mean or break the query.
my $d1 = timegm(0, 0, 10, 5, 0, 2026) * 1000;   # 2026-01-05 10:00 UTC
my $d2 = $d1 + $day_ms;
my $d3 = $d2 + $day_ms;
my @rows = (
	[ 'steps-fixture', $d1, '[{"steps":400,"timestamp":' . $d1 . '},{"steps":600,"timestamp":' . ($d1 + 60_000) . '}]' ],
	[ 'steps-fixture', $d2, '[{"steps":2000,"ts":' . $d2 . '}]' ],
	[ 'steps-fixture', $d3, '[{"steps":3000}]' ],
	[ 'steps-fixture', $d3, '[{"speed":"4.28","ts":' . $d3 . '}]' ],
	[ 'steps-fixture', $d3, 'this is not json' ],
	[ 'steps-fixture', $d1, '[{"steps":999,"timestamp":' . (timegm(0, 0, 10, 5, 0, 1990) * 1000) . '}]' ],
	[ 'steps-fixture', $d3, '[{"steps":9999,"timestamp":' . (timegm(0, 0, 10, 5, 0, 2101) * 1000) . '}]' ],
);
for my $row (@rows) {
	&subs::db_query(
		'insert into appointments (app, timestamp, measures) values (?, ?, ?)',
		@{$row}
	);
}

# --------------------------------------------------------------- the answer
my $got = help::data_plan_question('how many steps on average do I record a day?');
ok( ref $got eq 'HASH' && ref $got->{'plan'} eq 'HASH', 'a steps question plans once the views exist' );
is( $got->{'confidence'}, 0.9, 'the view is a clear source' );
my $plan = $got->{'plan'} || {};
is( $plan->{'table'}, 'steps_daily_house', 'an unscoped mean reads the whole-house view' );
is( $plan->{'metric'}, 'avg', 'the metric is avg' );
is( $plan->{'column'}, 'steps', 'the column is steps' );
ok( !$plan->{'range'}, 'a question naming no period averages every recorded day' );
ok( !$plan->{'filters'}, 'no activity names no app' );

my $result = &subs::data_query_run($plan);
is( $result->{'ok'}, 1, 'the plan runs' ) or diag($result->{'error'});
is( $result->{'row_count'}, 1, 'an ungrouped average is one row' );
is_deeply( $result->{'columns'}, ['avg_steps'], 'the average is named avg_steps' );
my $avg = $result->{'rows'}[0]{'avg_steps'};
ok( defined $avg && $avg =~ /^\d+(?:\.\d+)?$/, 'the average is a number' );
is( sprintf('%.1f', $avg), '2000.0',
	'the average is the three daily totals, not every reading' );

# The daily rows behind the mean are the per-app view's own read, so a bad row
# cannot hide: day one sums its two readings, day three ignores the non-steps
# and the out-of-window ones.
my $daily = &subs::db_query(
	'select day, app, steps, readings from steps_daily where app = ? and day >= ? and day <= ? order by day',
	'steps-fixture', '2026-01-01', '2026-01-31'
)->hashes;
is_deeply( [ map { 0 + $_->{'steps'} } @{$daily} ], [ 1000, 2000, 3000 ],
	'each day is the sum of the steps readings that carry its own reading time' );
is_deeply( [ map { $_->{'app'} } @{$daily} ], [ ('steps-fixture') x 3 ],
	'each row carries the app that owns its readings' );

# A period total is the sum the same view can answer, so one source serves both
# the "how many" and the "on average" shapes.
my $total = &subs::data_query_run({
	table  => 'steps_daily_house',
	metric => 'sum',
	column => 'steps',
	range  => { column => 'day', from => '2026-01-01', to => '2026-01-31' },
});
is( $total->{'ok'}, 1, 'the same view answers a period total' );
is( 0 + $total->{'rows'}[0]{'sum_steps'}, 6000, 'the period total is the three day sums' );

# --------------------------------------------------------------- two owners
# A second app logs steps on the same three days. The per-app average is 500; the
# whole-house mean is now (1500 + 2500 + 3500) / 3 = 2500, not the 1250 a naive
# average of the six per-app rows would give. That is why the unscoped mean
# reads steps_daily_house and an activity reads steps_daily.
for my $day ( $d1, $d2, $d3 ) {
	&subs::db_query(
		'insert into appointments (app, timestamp, measures) values (?, ?, ?)',
		'steps-walk-fixture', $day, '[{"steps":500,"timestamp":' . $day . '}]'
	);
}

my $walk_plan = {
	table   => 'steps_daily',
	metric  => 'avg',
	column  => 'steps',
	filters => [ { column => 'app', op => '=', value => 'steps-walk-fixture' } ],
};
my $walk = &subs::data_query_run($walk_plan);
is( $walk->{'ok'}, 1, 'the per-app average runs' ) or diag($walk->{'error'});
is( sprintf('%.1f', $walk->{'rows'}[0]{'avg_steps'}), '500.0',
	'an activity average is that app-day mean' );

my $walk_total = &subs::data_query_run({
	%{$walk_plan},
	metric => 'sum',
	range  => { column => 'day', from => '2026-01-01', to => '2026-01-31' },
});
is( 0 + $walk_total->{'rows'}[0]{'sum_steps'}, 1500, 'an activity period total is that app' );

my $house_after = &subs::data_query_run($plan);
is( sprintf('%.1f', $house_after->{'rows'}[0]{'avg_steps'}), '2500.0',
	'the whole-house mean stays the mean of day totals, not of per-app rows' );

my $app_days = &subs::db_query('select count(*) AS n from steps_daily where app like ?', 'steps-%')->hashes->[0]{'n'};
is( 0 + $app_days, 6, 'the per-app view has one row per app and day' );
my $house_days = &subs::db_query('select count(*) AS n from steps_daily_house')->hashes->[0]{'n'};
is( 0 + $house_days, 3, 'the whole-house view has one row per day' );

done_testing();

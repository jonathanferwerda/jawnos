# tests-for: database/schema.sql lib/JawnOS/Domain/DataCatalog.pm lib/JawnOS/Domain/DataQuery.pm lib/JawnOS/Domain/Migrations.pm perl/help.pl
# covers:    The typed path for a steps question. The readings live inside
#           appointments.measures (JSON), which no column sum can total, so
#           database/schema.sql declares the read-only steps_daily view: one
#           house-zone day per row, the summed steps and how many readings
#           contributed. A fixture database proves the view statement executes,
#           the catalogue exposes it, a non-JSON or out-of-window reading never
#           breaks or skews the read, and "how many steps on average do I record
#           a day?" plans an avg(steps) and answers from the house data. With the
#           view absent the planner invents nothing and the engine refuses by
#           name with the catalogue's valid tables.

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

# The schema's own statement is the source of the view: read it, never restate
# it, so a change to database/schema.sql cannot drift from this test.
my $schema = do {
	open(my $fh, '<', root() . '/database/schema.sql') or die "schema.sql: $!";
	local $/;
	<$fh>;
};
my ($view_sql) = grep { /create\s+view\s+if\s+not\s+exists\s+steps_daily/i }
	split /;[ \t]*\n/, $schema;
ok(defined $view_sql && length $view_sql, 'schema.sql declares the steps_daily view');

sub clear_catalog {
	no warnings 'once';
	$subs::DATA_CATALOG_TABLES = undef;
	%subs::DATA_CATALOG_TABLE_SET = ();
	%subs::DATA_CATALOG_COLUMNS = ();
	%subs::DATA_CATALOG_TABLE = ();
}

# --------------------------------------------------------------- absent view
# An older install that has not run the migration has no view. The planner must
# not invent a source, and the engine's refusal names the catalogue instead.
&subs::db_query('drop view if exists steps_daily');
&subs::db_query('delete from appointments where app = ?', 'steps-fixture');
&clear_catalog();

is( help::data_plan_question('how many steps on average do I record a day?'), undef,
	'without the view a steps question is not planned into an invented table' );

my $refused = &subs::data_query_run({ table => 'steps_daily', metric => 'avg', column => 'steps' });
is( $refused->{'ok'}, 0, 'a plan naming the absent view is refused' );
like( $refused->{'error'}, qr/unknown table 'steps_daily'/, 'the refusal names the unknown table' );
like( $refused->{'error'}, qr/valid tables: .*\bappointments\b/,
	'and lists the catalogue names a model can correct with' );

# --------------------------------------------------------------- the view
my $made = eval { &subs::db_query($view_sql); 1 };
ok( $made, 'the schema statement creates the view' ) or diag($@);
&clear_catalog();

ok( (grep { $_ eq 'steps_daily' } @{ &subs::data_catalog_tables() }),
	'the catalogue lists the view beside the tables' );
my $spec = &subs::data_catalog_table('steps_daily');
is( ref $spec, 'HASH', 'the catalogue describes the view' );
my %columns = map { $_->{'name'} => 1 } @{ $spec->{'columns'} || [] };
ok( $columns{'day'} && $columns{'steps'}, 'the view carries day and steps' );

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
ok( ref $got eq 'HASH' && ref $got->{'plan'} eq 'HASH', 'a steps question plans once the view exists' );
is( $got->{'confidence'}, 0.9, 'the view is a clear source' );
my $plan = $got->{'plan'} || {};
is( $plan->{'table'}, 'steps_daily', 'the plan reads the steps view' );
is( $plan->{'metric'}, 'avg', 'the metric is avg' );
is( $plan->{'column'}, 'steps', 'the column is steps' );
ok( !$plan->{'range'}, 'a question naming no period averages every recorded day' );

my $result = &subs::data_query_run($plan);
is( $result->{'ok'}, 1, 'the plan runs' ) or diag($result->{'error'});
is( $result->{'row_count'}, 1, 'an ungrouped average is one row' );
is_deeply( $result->{'columns'}, ['avg_steps'], 'the average is named avg_steps' );
my $avg = $result->{'rows'}[0]{'avg_steps'};
ok( defined $avg && $avg =~ /^\d+(?:\.\d+)?$/, 'the average is a number' );
is( sprintf('%.1f', $avg), '2000.0',
	'the average is the three daily totals, not every reading' );

# The daily rows behind the mean are the view's own read, so a bad row cannot
# hide: day one sums its two readings, day three ignores the non-steps and the
# out-of-window ones.
my $daily = &subs::db_query(
	'select day, steps, readings from steps_daily where day >= ? and day <= ? order by day',
	'2026-01-01', '2026-01-31'
)->hashes;
is_deeply( [ map { 0 + $_->{'steps'} } @{$daily} ], [ 1000, 2000, 3000 ],
	'each day is the sum of the steps readings that carry its own reading time' );

# A period total is the sum the same view can answer, so one source serves both
# the "how many" and the "on average" shapes.
my $total = &subs::data_query_run({
	table  => 'steps_daily',
	metric => 'sum',
	column => 'steps',
	range  => { column => 'day', from => '2026-01-01', to => '2026-01-31' },
});
is( $total->{'ok'}, 1, 'the same view answers a period total' );
is( 0 + $total->{'rows'}[0]{'sum_steps'}, 6000, 'the period total is the three day sums' );

done_testing();

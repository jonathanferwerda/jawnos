# tests-for: database/schema.sql lib/JawnOS/Domain/DataCatalog.pm lib/JawnOS/Domain/DataQuery.pm lib/JawnOS/Domain/Migrations.pm perl/help.pl
# covers:    The typed path for a steps question. The readings live inside
#           appointments.measures (JSON), which no column sum can total, so
#           database/schema.sql declares three read-only views: steps_daily (the
#           whole person's house-zone day, house walking included),
#           steps_in_session (each reading tagged with the walk/drive action
#           window that encloses it, widened by a named 2-minute buffer) and
#           steps_per_session (the per-session rollup: every action session, with
#           an activity-rate estimate for one that has no reading). A sandbox
#           database built from database/schema.sql proves the session join:
#           readings inside a walk count toward that walk, readings outside do
#           not, a late reading inside the buffer counts and a 5-minute-late one
#           does not, a drive tags its readings driving and its rate never feeds
#           the walk, an overlap takes the latest start and the reading appears
#           once, and a pos='idea' walk row is not a session. A walk with no
#           reading is estimated from measured walk sessions (10 min/1000 steps
#           gives 100/min, so a 20-minute walk is 2000 and the mean is 1500);
#           an activity with no measured session invents nothing and its mean is
#           null, not zero. The daily total still includes the outside (house)
#           readings. The catalogue exposes the views; a walk question
#           reads steps_per_session filtered by session_app while a daily
#           question reads steps_daily; an unknown activity is refused, not
#           widened. With the views absent the planner invents nothing and the
#           engine refuses by name with the catalogue's valid tables.

use strict;
use warnings;
use utf8;

use FindBin;
use lib "$FindBin::Bin/lib", "t/lib", "$FindBin::Bin/../lib";
use Test::More;
use Time::Local qw(timegm);
use File::Temp qw(tempdir);
use File::Copy qw(copy);
use DBI;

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
my %view_sql;
for my $statement ( split /;[ \t]*\n/, $schema ) {
	next unless $statement =~ /create\s+view\s+if\s+not\s+exists\s+(\w+)/i;
	$view_sql{$1} = $statement;
}
for my $name (qw(steps_daily steps_in_session steps_per_session)) {
	ok( defined $view_sql{$name} && length $view_sql{$name},
		"schema.sql declares the $name view" );
}

# The late-reading window is one named value, referenced on both sides, so the
# buffer cannot drift between the before-start and after-stop bounds.
my $in_session_sql = $view_sql{'steps_in_session'} // '';
like( $in_session_sql, qr/session_buffer\(ms\)\s+AS\s+\(VALUES\s*\(120000\)\)/,
	'the 2-minute buffer is a single named value in the session view' );
is( scalar( () = $in_session_sql =~ /SELECT\s+ms\s+FROM\s+session_buffer/gi ), 2,
	'and both sides of the window reference that one value' );

sub clear_catalog {
	no warnings 'once';
	$subs::DATA_CATALOG_TABLES = undef;
	%subs::DATA_CATALOG_TABLE_SET = ();
	%subs::DATA_CATALOG_COLUMNS = ();
	%subs::DATA_CATALOG_TABLE = ();
}

# ------------------------------------------------------- the schema fixture
# Build a throwaway database from database/schema.sql alone (no factory seed),
# so the views under test are the shipped statements against the shipped table.
my $schema_dir = tempdir(CLEANUP => 1);
copy( root() . '/database/schema.sql', "$schema_dir/schema.sql" )
	or die "copy schema.sql: $!";
my $fresh = &subs::database_bootstrap(dir => $schema_dir);
ok( defined $fresh && -s $fresh, 'a sandbox database builds from schema.sql' );
my $dbh = DBI->connect("dbi:SQLite:dbname=$fresh", '', '',
	{ RaiseError => 1, PrintError => 0 });
ok($dbh, 'the schema database opens');

sub fixture_row {
	my (%row) = @_;
	$dbh->do(
		'insert into appointments (app, timestamp, stop_timestamp, pos, measures, uuid)
			values (?, ?, ?, ?, ?, ?)',
		undef,
		map { $row{$_} } qw(app timestamp stop_timestamp pos measures uuid)
	);
}

my $jan5 = ts(2026, 1, 5, 10, 0, 0);
my $jan6 = ts(2026, 1, 6, 9, 0, 0);
my $jan7 = ts(2026, 1, 7, 8, 0, 0);
my $at = sub { my ($base, $minutes) = @_; return $base + $minutes * 60_000 };

# Jan 5: a walk from 10:00 to 11:00 holds two readings (1000 steps); a third
# reading at noon sits outside any session and is house walking.
fixture_row(app => 'walk', timestamp => $jan5, stop_timestamp => $at->($jan5, 60), pos => 'action', measures => undef, uuid => 'w1');
fixture_row(app => 'me', timestamp => $jan5, stop_timestamp => undef, pos => 'person', uuid => 'r1',
	measures => '[{"steps":400,"timestamp":' . $at->($jan5, 10) . '}]');
fixture_row(app => 'me', timestamp => $jan5, stop_timestamp => undef, pos => 'person', uuid => 'r2',
	measures => '[{"steps":600,"timestamp":' . $at->($jan5, 20) . '}]');
fixture_row(app => 'me', timestamp => $jan5, stop_timestamp => undef, pos => 'person', uuid => 'r3',
	measures => '[{"steps":300,"timestamp":' . $at->($jan5, 120) . '}]');

# Jan 6: a drive from 09:00 to 09:30 holds one reading; a house reading at 18:00
# sits outside it.
fixture_row(app => 'driving', timestamp => $jan6, stop_timestamp => $at->($jan6, 30), pos => 'action', measures => undef, uuid => 'd1');
fixture_row(app => 'me', timestamp => $jan6, stop_timestamp => undef, pos => 'person', uuid => 'r4',
	measures => '[{"steps":50,"timestamp":' . $at->($jan6, 10) . '}]');
fixture_row(app => 'me', timestamp => $jan6, stop_timestamp => undef, pos => 'person', uuid => 'r5',
	measures => '[{"steps":200,"timestamp":' . $at->($jan6, 540) . '}]');

# Jan 7: two overlapping sessions. The walk starts at 08:00 and a drive at 08:30;
# a reading at 08:45 is inside both, so the latest start (the drive) owns it and
# it appears once. A pos='idea' walk row spans the evening but is not a session,
# so the 19:00 reading stays outside every session.
fixture_row(app => 'walk', timestamp => $jan7, stop_timestamp => $at->($jan7, 60), pos => 'action', measures => undef, uuid => 'w2');
fixture_row(app => 'driving', timestamp => $at->($jan7, 30), stop_timestamp => $at->($jan7, 60), pos => 'action', measures => undef, uuid => 'd2');
fixture_row(app => 'walk', timestamp => $at->($jan7, -60), stop_timestamp => $at->($jan7, 900), pos => 'idea', measures => undef, uuid => 'idea1');
fixture_row(app => 'me', timestamp => $jan7, stop_timestamp => undef, pos => 'person', uuid => 'r6',
	measures => '[{"steps":25,"timestamp":' . $at->($jan7, 5) . '}]');
fixture_row(app => 'me', timestamp => $jan7, stop_timestamp => undef, pos => 'person', uuid => 'r7',
	measures => '[{"steps":70,"timestamp":' . $at->($jan7, 45) . '}]');
fixture_row(app => 'me', timestamp => $jan7, stop_timestamp => undef, pos => 'person', uuid => 'r8',
	measures => '[{"steps":500,"timestamp":' . $at->($jan7, 660) . '}]');

# Furniture that must never count: no steps, not JSON, and one out of the
# plausible window (1990).
fixture_row(app => 'me', timestamp => $jan7, stop_timestamp => undef, pos => 'person', uuid => 'r9',
	measures => '[{"speed":"4.28","ts":' . $at->($jan7, 720) . '}]');
fixture_row(app => 'me', timestamp => $jan7, stop_timestamp => undef, pos => 'person', uuid => 'r10',
	measures => 'this is not json');
fixture_row(app => 'me', timestamp => $jan7, stop_timestamp => undef, pos => 'person', uuid => 'r11',
	measures => '[{"steps":999,"timestamp":' . (timegm(0, 0, 10, 5, 0, 1990) * 1000) . '}]');

# ------------------------------------------------------- the session join
my $readings = $dbh->selectall_arrayref(
	'select ts, steps, owner_app, session_app, session_uuid, session_start, session_stop, session_day
		from steps_in_session order by ts', { Slice => {} });
is( scalar @{$readings}, 8,
	'every step reading appears once, and the non-step furniture never does' );

my %by_uuid;
for my $row ( @{$readings} ) {
	push @{ $by_uuid{ $row->{'session_uuid'} // 'none' } }, $row;
}
is( scalar @{ $by_uuid{'w1'} || [] }, 2, 'both readings inside the first walk count toward it' );
is_deeply(
	[ map { 0 + $_->{'steps'} } @{ $by_uuid{'w1'} } ],
	[ 400, 600 ],
	'the walk carries both readings'
);
is( scalar @{ $by_uuid{'d1'} || [] }, 1, 'the reading inside the drive is tagged driving' );
is( $by_uuid{'d1'}[0]{'session_app'}, 'driving', 'and its session app is driving, not the reading owner' );
is( $by_uuid{'d1'}[0]{'owner_app'}, 'me', 'the reading still names its own owner app' );
is( scalar @{ $by_uuid{'none'} || [] }, 3,
	'readings outside a session are untagged, including the pos=idea span' );
my ($idea_reading) = grep { $_->{'ts'} == $at->($jan7, 660) } @{ $readings };
ok( $idea_reading && !defined $idea_reading->{'session_uuid'},
	'a reading under a pos=idea walk row is still outside every session' );

my ($overlap) = grep { $_->{'ts'} == $at->($jan7, 45) } @{ $readings };
ok( $overlap, 'the overlapping reading is present exactly once' );
is( $overlap->{'session_uuid'}, 'd2', 'the latest-starting session owns an overlap' );
is( $overlap->{'session_app'}, 'driving', 'which is the drive' );
is( 0 + $overlap->{'session_start'}, $at->($jan7, 30), 'its start is the drive start' );
is( 0 + $overlap->{'session_stop'}, $at->($jan7, 60), 'and its stop is the drive stop' );
is( $overlap->{'session_day'}, '2026-01-07', 'the session day is the local day of its start' );

# ------------------------------------------------------- migration order
# An existing database gets the new shape from the migration list, which must
# drop the dependent session rollup before the per-reading view and that before
# the daily view, then create them in the reverse order.
my $commands = &subs::update_database({ duty => 'list' });
my @view_order = map { /(steps_(?:daily|in_session|per_session))/i ? $1 : () }
	grep { /^\s*(?:drop|create)\s+view\s+(?:if\s+exists\s+|if\s+not\s+exists\s+)?steps_/i }
	@{ $commands || [] };
is_deeply( \@view_order,
	[ qw(steps_per_session steps_in_session steps_daily steps_daily steps_in_session steps_per_session) ],
	'the migration drops and recreates the views in dependency order' );

# ------------------------------------------------------- the session rollup
my $sessions = $dbh->selectall_arrayref(
	'select session_app, session_uuid, session_start, session_stop, session_day,
		steps, readings, duration_ms, rate_per_min, estimated_steps, steps_best, estimated
		from steps_per_session order by session_start', { Slice => {} });
is( scalar @{$sessions}, 4, 'one row per action session (all four have readings here)' );
my %session = map { $_->{'session_uuid'} => $_ } @{$sessions};
is( 0 + $session{'w1'}{'steps'}, 1000, 'the first walk sums its two readings' );
is( 0 + $session{'w1'}{'readings'}, 2, 'with their count' );
is( 0 + $session{'w1'}{'duration_ms'}, 3600000, 'its duration is the real 60-minute window' );
is( 0 + $session{'w1'}{'steps_best'}, 1000, 'a measured session\'s best is its measured steps' );
is( 0 + $session{'w1'}{'estimated'}, 0, 'and it is not flagged estimated' );
is( 0 + $session{'w2'}{'steps'}, 25, 'the second walk keeps only its own reading' );
is( 0 + $session{'d1'}{'steps'}, 50, 'the first drive sums its reading' );
is( 0 + $session{'d2'}{'steps'}, 70, 'the overlapping drive keeps the overlap reading' );
is( $session{'d2'}{'session_day'}, '2026-01-07', 'and carries its own start day' );
ok( !exists $session{'idea1'}, 'a pos=idea walk row is not a session' );

my ($walk_avg) = $dbh->selectrow_array(
	"select avg(steps) from steps_per_session where session_app = 'walk'");
is( sprintf('%.1f', $walk_avg), '512.5',
	'average steps per walk is the mean of the walk sessions' );
my ($walk_total) = $dbh->selectrow_array(
	"select sum(steps) from steps_per_session where session_app = 'walk'");
is( 0 + $walk_total, 1025, 'the walk session total is 1000 + 25' );
my ($drive_total) = $dbh->selectrow_array(
	"select sum(steps) from steps_per_session where session_app = 'driving'");
is( 0 + $drive_total, 120, 'the driving session total is 50 + 70' );

# ------------------------------------------------------- the daily total
my $daily_rows = $dbh->selectall_arrayref(
	'select day, steps, readings from steps_daily order by day', { Slice => {} });
is_deeply(
	[ map { [ $_->{'day'}, 0 + $_->{'steps'}, 0 + $_->{'readings'} ] } @{$daily_rows} ],
	[ [ '2026-01-05', 1300, 3 ], [ '2026-01-06', 250, 2 ], [ '2026-01-07', 595, 3 ] ],
	'the daily total is the whole person, house walking and session readings alike'
);
my ($all_steps) = $dbh->selectrow_array('select sum(steps) from steps_daily');
is( 0 + $all_steps, 2145, 'the daily total includes the readings outside every session' );
my ($session_steps) = $dbh->selectrow_array('select sum(steps) from steps_per_session');
is( 0 + $session_steps, 1145,
	'the session total is smaller: house walking is in the day, not in a walk' );

$dbh->disconnect;

# ------------------------------------------------------- estimates and buffer
# A second sandbox isolates the estimate fixture: w1 is a 10-minute walk with
# 1000 measured steps, so the walk rate is 100 steps/min and the 20-minute
# unmeasured w2 estimates 2000. The drive's reading is measured for driving only
# (its 300 steps over 30 minutes would move the walk rate to 32.5 if it leaked).
my $est_dir = tempdir(CLEANUP => 1);
copy( root() . '/database/schema.sql', "$est_dir/schema.sql" )
	or die "copy schema.sql: $!";
my $est = &subs::database_bootstrap(dir => $est_dir);
ok( defined $est && -s $est, 'a second sandbox builds for the estimate fixture' );
my $edbh = DBI->connect("dbi:SQLite:dbname=$est", '', '',
	{ RaiseError => 1, PrintError => 0 });
ok($edbh, 'the estimate database opens');

sub est_row {
	my (%row) = @_;
	$edbh->do(
		'insert into appointments (app, timestamp, stop_timestamp, pos, measures, uuid)
			values (?, ?, ?, ?, ?, ?)',
		undef,
		map { $row{$_} } qw(app timestamp stop_timestamp pos measures uuid)
	);
}

my $feb1 = ts(2026, 2, 1, 10, 0, 0);
my $feb2 = $feb1 + $day_ms;
my $feb3 = $feb2 + $day_ms;

# w1: a 10-minute walk with 1000 measured steps.
est_row(app => 'walk', timestamp => $feb1, stop_timestamp => $at->($feb1, 10),
	pos => 'action', measures => undef, uuid => 'ew1');
est_row(app => 'me', timestamp => $feb1, stop_timestamp => undef, pos => 'person', uuid => 'er1',
	measures => '[{"steps":1000,"timestamp":' . $at->($feb1, 5) . '}]');
# w2: a 20-minute walk with no reading.
est_row(app => 'walk', timestamp => $feb2, stop_timestamp => $at->($feb2, 20),
	pos => 'action', measures => undef, uuid => 'ew2');
# A drive reading: it feeds the driving rate, never the walk rate.
est_row(app => 'driving', timestamp => $feb3, stop_timestamp => $at->($feb3, 30),
	pos => 'action', measures => undef, uuid => 'ed1');
est_row(app => 'me', timestamp => $feb3, stop_timestamp => undef, pos => 'person', uuid => 'er2',
	measures => '[{"steps":300,"timestamp":' . $at->($feb3, 10) . '}]');

# The buffer: b1 gets a reading 1 minute after its stop; b2 gets one 5 minutes
# after its stop, outside the 2-minute window.
my $feb4 = $feb3 + $day_ms;
est_row(app => 'buffer', timestamp => $feb4, stop_timestamp => $at->($feb4, 30),
	pos => 'action', measures => undef, uuid => 'eb1');
est_row(app => 'me', timestamp => $feb4, stop_timestamp => undef, pos => 'person', uuid => 'er3',
	measures => '[{"steps":600,"timestamp":' . $at->($feb4, 31) . '}]');
my $feb5 = $feb4 + $day_ms;
est_row(app => 'buffer', timestamp => $feb5, stop_timestamp => $at->($feb5, 30),
	pos => 'action', measures => undef, uuid => 'eb2');
est_row(app => 'me', timestamp => $feb5, stop_timestamp => undef, pos => 'person', uuid => 'er4',
	measures => '[{"steps":999,"timestamp":' . $at->($feb5, 35) . '}]');

# Nothing recorded for stillness: no rate, so no estimate and a null mean. These
# sit on their own days so they never overlap a measured walk.
my $feb6 = $feb5 + $day_ms;
my $feb7 = $feb6 + $day_ms;
est_row(app => 'stillness', timestamp => $feb6, stop_timestamp => $at->($feb6, 10),
	pos => 'action', measures => undef, uuid => 'es1');
est_row(app => 'stillness', timestamp => $feb7, stop_timestamp => $at->($feb7, 20),
	pos => 'action', measures => undef, uuid => 'es2');

my $est_rows = $edbh->selectall_arrayref(
	'select session_app, session_uuid, steps, readings, duration_ms, rate_per_min,
		estimated_steps, steps_best, estimated from steps_per_session
		order by session_start, session_uuid', { Slice => {} });
my %est = map { $_->{'session_uuid'} => $_ } @{$est_rows};

is( sprintf('%.1f', $est{'ew1'}{'rate_per_min'}), '100.0',
	'the walk rate is its measured steps per minute (1000 over 10)' );
is( 0 + $est{'ew1'}{'estimated'}, 0, 'a measured walk is not estimated' );
ok( !defined $est{'ew1'}{'estimated_steps'},
	'a measured session carries no estimate of its own' );
is( 0 + $est{'ew1'}{'steps_best'}, 1000, 'its best is the measured steps' );
is( 0 + $est{'ew2'}{'steps'}, 0, 'an unmeasured walk reports zero measured steps' );
is( 0 + $est{'ew2'}{'readings'}, 0, 'and no readings' );
is( 0 + $est{'ew2'}{'duration_ms'}, 1200000, 'with its real 20-minute duration, no buffer' );
is( 0 + $est{'ew2'}{'estimated_steps'}, 2000, 'the 20-minute walk estimates 100 * 20' );
is( 0 + $est{'ew2'}{'steps_best'}, 2000, 'and steps_best is that estimate' );
is( 0 + $est{'ew2'}{'estimated'}, 1, 'flagged estimated' );
is( sprintf('%.1f', $est{'ed1'}{'rate_per_min'}), '10.0',
	'the drive has its own rate, 300 over 30' );
is( 0 + $est{'ew2'}{'estimated_steps'}, 2000,
	'the drive reading never feeds the walk rate' );

my ($est_avg) = $edbh->selectrow_array(
	"select avg(steps_best) from steps_per_session where session_app = 'walk'");
is( sprintf('%.1f', $est_avg), '1500.0',
	'average steps per walk includes the imputed 2000, not just the measured 1000' );
my ($measured_avg) = $edbh->selectrow_array(
	"select avg(steps) from steps_per_session where session_app = 'walk'");
is( sprintf('%.1f', $measured_avg), '500.0',
	'a measured-only mean would count the silent walk as zero' );

my ($after_one) = $edbh->selectrow_array(
	'select session_uuid from steps_in_session where ts = ?', undef, $at->($feb4, 31));
is( $after_one, 'eb1', 'a reading 1 minute after a stop still belongs to the session' );
my ($after_five) = $edbh->selectrow_array(
	'select session_uuid from steps_in_session where ts = ?', undef, $at->($feb5, 35));
ok( !defined $after_five, 'a reading 5 minutes after a stop is outside the buffer' );
my ($b1_readings) = $edbh->selectrow_array(
	'select readings from steps_per_session where session_uuid = ?', undef, 'eb1');
is( 0 + $b1_readings, 1, 'the buffered reading is counted for its walk' );

ok( !defined $est{'es1'}{'steps_best'},
	'an activity with no measured session has no estimate to invent' );
ok( !defined $est{'es1'}{'estimated_steps'}, 'so its estimated_steps is null' );
is( 0 + $est{'es1'}{'estimated'}, 0, 'and the flag stays zero' );
my ($still_avg) = $edbh->selectrow_array(
	"select avg(steps_best) from steps_per_session where session_app = 'stillness'");
ok( !defined $still_avg, 'its mean is unknown, never reported as zero' );

$edbh->disconnect;

# ------------------------------------------------------- absent views
# An older install that has not run the migration has no view. The planner must
# not invent a source, and the engine's refusal names the catalogue instead.
&subs::db_query('drop view if exists steps_per_session');
&subs::db_query('drop view if exists steps_in_session');
&subs::db_query('drop view if exists steps_daily');
&subs::db_query('delete from appointments where app = ?', 'steps-fixture');
&clear_catalog();

is( help::data_plan_question('how many steps on average do I record a day?'), undef,
	'without the views a daily steps question is not planned into an invented table' );
is( help::data_plan_question('average steps per walk'), undef,
	'and a walk steps question is not planned either' );

my $refused = &subs::data_query_run({ table => 'steps_daily', metric => 'avg', column => 'steps' });
is( $refused->{'ok'}, 0, 'a plan naming the absent daily view is refused' );
like( $refused->{'error'}, qr/unknown table 'steps_daily'/, 'the refusal names the unknown table' );
like( $refused->{'error'}, qr/valid tables: .*\bappointments\b/,
	'and lists the catalogue names a model can correct with' );

# ------------------------------------------------------- the views
for my $name (qw(steps_daily steps_in_session steps_per_session)) {
	my $made = eval { &subs::db_query($view_sql{$name}); 1 };
	ok( $made, "the schema statement creates $name" ) or diag($@);
}
&clear_catalog();

for my $name (qw(steps_daily steps_in_session steps_per_session)) {
	ok( (grep { $_ eq $name } @{ &subs::data_catalog_tables() }),
		"the catalogue lists $name beside the tables" );
}
my $daily_spec = &subs::data_catalog_table('steps_daily');
is( ref $daily_spec, 'HASH', 'the catalogue describes the daily view' );
my %daily_cols = map { $_->{'name'} => 1 } @{ $daily_spec->{'columns'} || [] };
ok( $daily_cols{'day'} && $daily_cols{'steps'}, 'the daily view carries day and steps' );
my $session_spec = &subs::data_catalog_table('steps_per_session');
is( ref $session_spec, 'HASH', 'the catalogue describes the per-session view' );
my %session_cols = map { $_->{'name'} => 1 } @{ $session_spec->{'columns'} || [] };
ok( $session_cols{'session_app'} && $session_cols{'session_day'} && $session_cols{'steps'},
	'the session rollup carries its app, start day and steps' );
ok( $session_cols{'steps_best'} && $session_cols{'estimated'} && $session_cols{'duration_ms'},
	'and the estimate columns a session answer needs' );

# ------------------------------------------------------- the planner
my $walk = help::data_plan_question('average steps per walk');
ok( ref $walk eq 'HASH' && ref $walk->{'plan'} eq 'HASH',
	'an average per walk plans once the views exist' );
my $walk_plan = $walk->{'plan'} || {};
is( $walk_plan->{'table'}, 'steps_per_session', 'the walk question reads the session rollup' );
is( $walk_plan->{'metric'}, 'avg', 'the metric is avg' );
is( $walk_plan->{'column'}, 'steps_best',
	'the column is steps_best, so an unmeasured walk is estimated, not dropped' );
is_deeply( $walk_plan->{'filters'},
	[ { column => 'session_app', op => '=', value => 'walk' } ],
	'the activity word resolves to the session app, never the reading owner' );
ok( !$walk_plan->{'range'}, 'a question naming no period averages every walk' );

my $walk_sum = help::_data_plan_steps('how many steps on my walk', '2026-01-05', '2026-01-07');
ok( ref $walk_sum eq 'HASH', 'a period walk total plans' );
is( $walk_sum->{'table'}, 'steps_per_session', 'it reads the session rollup' );
is( $walk_sum->{'metric'}, 'sum', 'a count word asks the total' );
is( $walk_sum->{'column'}, 'steps_best', 'and sums the measured-or-estimated steps' );
is_deeply( $walk_sum->{'range'},
	{ column => 'session_day', from => '2026-01-05', to => '2026-01-07' },
	'the period applies to the session start day, consistently with the daily read' );
my $built = &subs::data_query_sql($walk_sum);
is( $built->{'ok'}, 1, 'the typed engine accepts the session plan' )
	or diag($built->{'error'});
like( $built->{'sql'}, qr/from "steps_per_session"/i,
	'and reads the per-session view, not the raw appointments log' );

my $drive_sum = help::_data_plan_steps('how many steps during my drive', '2026-01-06', '2026-01-06');
ok( ref $drive_sum eq 'HASH', 'a drive question plans' );
is_deeply( $drive_sum->{'filters'},
	[ { column => 'session_app', op => '=', value => 'driving' } ],
	'drive resolves to the driving session app' );

is( help::data_plan_question('how many steps during my swim last week'), undef,
	'an unknown activity is refused, not widened into every reading' );
is( help::data_plan_question('how many steps during my swim'), undef,
	'even without a period, an unknown activity is refused' );

my $today = help::data_plan_question('how many steps did I take today');
ok( ref $today eq 'HASH' && ref $today->{'plan'} eq 'HASH', 'a daily steps question plans' );
is( $today->{'plan'}{'table'}, 'steps_daily',
	'a question that names no activity reads the whole person\'s day' );

# ------------------------------------------------------- the daily answer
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

my $got = help::data_plan_question('how many steps on average do I record a day?');
ok( ref $got eq 'HASH' && ref $got->{'plan'} eq 'HASH', 'a steps question plans once the view exists' );
is( $got->{'confidence'}, 0.9, 'the view is a clear source' );
my $plan = $got->{'plan'} || {};
is( $plan->{'table'}, 'steps_daily', 'the daily plan reads the steps view' );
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

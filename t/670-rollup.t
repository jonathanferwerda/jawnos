# tests-for: lib/JawnOS/Domain/Rollup.pm scripts/rollup_refresh.pl lib/JawnOS/Domain/JawncodeTick.pm lib/JawnOS/Domain/Loader.pm database/schema.sql lib/JawnOS/Domain/Migrations.pm
# covers:    the appointment rollups: an existing database gets the daily and
#            time-of-day tables and their unique indexes from update_database, a
#            full refresh buckets appointments by the HOUSE zone day (not the
#            box's UTC day), count includes every plausible row while total_ms
#            sums only max(0, stop - start) from a plausible stop, an instant
#            outside 2000-01-01..now+365days is skipped and reported (a 3024 or
#            1999 row never mints a day, while next year's plan is included),
#            the time-of-day rollup reads only past starts in the house zone and
#            splits weekday from weekend, a future row is in the daily aggregate
#            but not the time-of-day one, a full rebuild is idempotent, check
#            reports the latest valid day and both tables, --full clears a bogus
#            day, a second pass replaces rather than duplicates, a deleted row
#            drops out on the next refresh, DataQuery reads the aggregate by day,
#            and the jawncode tick calls the refresh once without letting a
#            failure fail the tick. Also pins the schema file and the script's
#            usage exit.

use strict;
use warnings;
no warnings 'once';
use utf8;

use FindBin;
use lib "$FindBin::Bin/lib", "t/lib", "$FindBin::Bin/../lib";
use Test::More;
use Time::Local qw(timegm);
use File::Slurp qw(read_file);
use IPC::Open3 qw(open3);
use Symbol qw(gensym);
use JawnOSTest;

subs::preload($_) for qw(
	rollup_refresh rollup_rebuild rollup_check update_database
	jawncode_tick_run jawncode_tick_context jawncode_vm_tick _jawncode_tick_mark_last
	jawncode_tick_due ai_house_dispatcher ai_house_me minion_grabber
	clock_zone_house clock_zone_adopt rightNow
	data_query_run data_catalog_tables
);

package FakeMinion;
sub lock   { return 1 }
sub unlock { return 1 }
package main;

# ---------------------------------------------------------------- registration
ok(subs::provides('rollup_refresh'), 'rollup_refresh is in the domain map');
ok(subs::provides('rollup_rebuild'), 'rollup_rebuild is in the domain map');
ok(subs::provides('rollup_check'),   'rollup_check is in the domain map');

# ---------------------------------------------------------------- the schema
my $schema = read_file(root() . '/database/schema.sql');
like($schema, qr/create table if not exists appointments_daily/i,
	'database/schema.sql defines appointments_daily');
like($schema, qr/unique index[^;]*idx1_appointments_daily[^;]*\(day, app, type\)/is,
	'the unique index is on (day, app, type)');
like($schema, qr/create table if not exists appointments_timeofday[^;]*avg_start_min/is,
	'database/schema.sql defines appointments_timeofday with avg_start_min');
like($schema, qr/unique index[^;]*idx1_appointments_timeofday[^;]*\(app, kind\)/is,
	'the time-of-day unique index is on (app, kind)');

# ---------------------------------------------------------------- an existing database
&subs::db_query('drop table if exists appointments_daily');
&subs::db_query('drop table if exists appointments_timeofday');
ok(!&subs::db_query(q{select 1 from sqlite_master where type = 'table' and name = 'appointments_daily'})->hashes->[0],
	'the fixture starts without appointments_daily');
ok(!&subs::db_query(q{select 1 from sqlite_master where type = 'table' and name = 'appointments_timeofday'})->hashes->[0],
	'and without appointments_timeofday');

# Make update_database run: the version guard would otherwise skip this house.
&subs::setting_setter({ app => '__president', setting => 'schema_version', value => 'rollup-test' });
eval { &subs::update_database({}) };
ok(&subs::db_query(q{select 1 from sqlite_master where type = 'table' and name = 'appointments_daily'})->hashes->[0],
	'update_database creates appointments_daily on an existing database') or diag($@ || '');
ok(&subs::db_query(q{select 1 from sqlite_master where type = 'index' and name = 'idx1_appointments_daily'})->hashes->[0],
	'update_database creates the unique index');
ok(&subs::db_query(q{select 1 from sqlite_master where type = 'table' and name = 'appointments_timeofday'})->hashes->[0],
	'update_database creates appointments_timeofday on an existing database');
ok(&subs::db_query(q{select 1 from sqlite_master where type = 'index' and name = 'idx1_appointments_timeofday'})->hashes->[0],
	'and its (app, kind) unique index');

my $before = &subs::rollup_check();
is($before->{'table'}, 1, 'rollup_check sees the table');
is($before->{'marker'}, 0, 'it is not marked ready yet');
is($before->{'stale'}, 1, 'an unmarked rollup is stale');

# ---------------------------------------------------------------- the fixtures
# America/New_York in early March is UTC-5, so the house day starts at 05:00 UTC.
# A=03:00Z and B=03:30Z are the previous house day; C..G are the 2nd. E's stop is
# before its start, so it must add 0 to total_ms while still counting.
my $at = sub { timegm(0, $_[1], $_[0], 2, 2, 126) * 1000 };   # 2026-03-02 UTC
my $A      = $at->(3, 0);
my $B      = $at->(3, 30);
my $C      = $at->(6, 0);
my $D      = $at->(6, 10);
my $D_STOP = $D + 90_000;
my $E      = $at->(7, 0);
my $E_STOP = $E - 600_000;
my $G      = $at->(6, 20);
my $G_STOP = $G + 300_000;
my $NOW    = $at->(12, 0);                                     # 07:00 house time

# An audit handful sits years in the future (one 15-digit instant has no date
# at all) and a couple are before the epoch. Neither may become a rollup day.
my $FUTURE = timegm(0, 0, 12, 4, 11, 1124) * 1000;             # 3024-12-04Z
my $PAST   = timegm(0, 0, 12, 31, 11, 99) * 1000;              # 1999-12-31Z
my $BAD_STOP = $at->(6, 30);                                   # valid start

# A dinner at a known local minute: America/New_York in late February and early
# March is UTC-5, so 23:30Z is 18:30 local (minute 1110). Friday is a weekday;
# Saturday and Sunday are the weekend at 18:00 (1080) and 18:30 (1110).
my $DINNER_FRI = timegm(0, 30, 23, 27, 1, 126) * 1000;         # Fri 18:30 local
my $DINNER_SAT = timegm(0, 0, 23, 28, 1, 126) * 1000;          # Sat 18:00 local
my $DINNER_SUN = timegm(0, 30, 23, 1, 2, 126) * 1000;          # Sun 18:30 local
# Next month and next year are inside the widened daily edge but after the clock,
# so they count in the daily aggregate and never in the time-of-day one.
my $AHEAD      = timegm(0, 0, 12, 15, 3, 126) * 1000;         # 2026-04-15
my $NEXTYEAR   = timegm(0, 0, 12, 1, 1, 127) * 1000;          # 2027-02-01

&subs::db_query(q{delete from appointments where app in ('rollup_fixture', 'rollup_future', 'rollup_past', 'rollup_badstop', 'rollup_dinner', 'rollup_ahead', 'rollup_nextyear')});
&subs::db_query(q{delete from appointments_daily where app in ('rollup_fixture', 'rollup_future', 'rollup_past', 'rollup_badstop', 'rollup_dinner', 'rollup_ahead', 'rollup_nextyear')});
&subs::db_query(q{delete from appointments_timeofday where app in ('rollup_fixture', 'rollup_dinner', 'rollup_ahead', 'rollup_nextyear')});
&subs::db_query(q{delete from settings where app = '__president' and setting = 'rollup_ready'});
for my $row (
	[ 'rollup_fixture', $A, 'walk', undef ],
	[ 'rollup_fixture', $B, 'walk', undef ],
	[ 'rollup_fixture', $C, 'walk', undef ],
	[ 'rollup_fixture', $D, 'walk', $D_STOP ],
	[ 'rollup_fixture', $E, 'walk', $E_STOP ],
	[ 'rollup_fixture', $G, 'run',  $G_STOP ],
	[ 'rollup_future',  $FUTURE, 'walk', undef ],
	[ 'rollup_past',    $PAST,   'walk', undef ],
	[ 'rollup_badstop', $BAD_STOP, 'walk', $FUTURE ],
	[ 'rollup_dinner',  $DINNER_FRI, 'dinner', undef ],
	[ 'rollup_dinner',  $DINNER_SAT, 'dinner', undef ],
	[ 'rollup_dinner',  $DINNER_SUN, 'dinner', undef ],
	[ 'rollup_ahead',   $AHEAD,   'plan', undef ],
	[ 'rollup_nextyear', $NEXTYEAR, 'plan', undef ],
) {
	&subs::db_query(
		'insert into appointments (app, timestamp, type, stop_timestamp) values (?, ?, ?, ?)',
		@{$row}
	);
}

# The house zone, not the box's UTC TZ: the test harness pins TZ=UTC.
local *subs::clock_zone_house = sub { return 'America/New_York' };

# ---------------------------------------------------------------- the first pass
my $first = &subs::rollup_refresh(now => $NOW);
ok($first->{'ok'}, 'the first refresh succeeds') or diag($first->{'error'} || '');
ok($first->{'rows'} >= 3, 'the first pass is a full backfill (the marker was absent)');
ok($first->{'rows'} > 0 && $first->{'days'} > 0, 'it reports rows and days');
ok($first->{'tod_rows'} > 0, 'it also reports time-of-day rows');
ok($first->{'skipped'} >= 2, 'the implausible future and past rows are reported as skipped')
	or diag('skipped=' . ($first->{'skipped'} // 'undef'));

is(&subs::db_query(q{select count(*) as n from appointments_daily where day like '3024%' or day like '1999%'})->hashes->[0]->{'n'},
	0, 'a 3024 or 1999 instant never mints a rollup day');
is(&subs::db_query(q{select count(*) as n from appointments_daily where app in ('rollup_future', 'rollup_past')})->hashes->[0]->{'n'},
	0, 'a future-only or past-only app has no rollup row');
my $bad_stop = &subs::db_query(
	q{select count, total_ms from appointments_daily where app = 'rollup_badstop'}
)->hashes->[0];
is(0 + ($bad_stop->{'count'} // 0), 1, 'an implausible stop still leaves the row in its day');
is(0 + ($bad_stop->{'total_ms'} // 0), 0, 'but its duration adds nothing');

my $fresh = &subs::rollup_check(now => $NOW);
ok($fresh->{'ok'}, 'rollup_check succeeds after the full refresh');
is($fresh->{'stale'}, 0, 'the check is fresh');
is($fresh->{'bogus_days'}, 0, 'no bogus rollup days');
ok($fresh->{'implausible'} >= 2, 'the check reports the implausible appointment rows');
ok(defined $fresh->{'latest'} && $fresh->{'latest'} !~ /^3024/,
	'the latest appointment day is the valid one, not 3024');
is($fresh->{'rollup_latest'}, $fresh->{'latest'}, 'the rollup covers the latest valid day');
is($fresh->{'tod_table'}, 1, 'check sees the time-of-day table');
ok($fresh->{'tod_rows'} > 0, 'and reports its rows');

my $daily = &subs::db_query(
	q{select day, app, type, count, total_ms, first_ts, last_ts from appointments_daily}
	. q{ where app = 'rollup_fixture' order by day, type}
)->hashes;
is(scalar @{$daily}, 3, 'the fixtures make three day/type rows');

my %by = map { ($_->{'day'} . '/' . $_->{'type'}) => $_ } @{$daily};
is(0 + $by{'2026-03-01/walk'}{'count'},   2, 'two rows fall on the previous house day');
is(0 + $by{'2026-03-01/walk'}{'total_ms'}, 0, 'no stopped rows means 0 ms');
is(0 + $by{'2026-03-01/walk'}{'first_ts'}, $A, 'first_ts is the earliest row');
is(0 + $by{'2026-03-01/walk'}{'last_ts'},  $B, 'last_ts is the latest row');

is(0 + $by{'2026-03-02/walk'}{'count'},   3, 'the walk group on the house day counts all three');
is(0 + $by{'2026-03-02/walk'}{'total_ms'}, 90_000,
	'only the positive stopped duration adds (the backwards stop adds 0)');
is(0 + $by{'2026-03-02/walk'}{'first_ts'}, $C, 'the day starts at its first timestamp');
is(0 + $by{'2026-03-02/walk'}{'last_ts'},  $E, 'and ends at its last');

is(0 + $by{'2026-03-02/run'}{'count'},   1, 'a second type is its own group');
is(0 + $by{'2026-03-02/run'}{'total_ms'}, 300_000, 'its duration is summed independently');

# ---------------------------------------------------------------- time of day
# rollup_fixture's past starts are 22:00/22:30 on Sunday (weekend) and
# 01:00/01:10/01:20/02:00 on Monday (weekday). The HOUSE zone is what is read.
my $tod_rows = &subs::db_query(
	q{select kind, avg_start_min, count, first_ts, last_ts from appointments_timeofday}
	. q{ where app = 'rollup_fixture'}
)->hashes;
my %tod = map { $_->{'kind'} => $_ } @{$tod_rows};
is(scalar @{$tod_rows}, 5,
	'the rollup writes all, weekday, weekend and the two days that have starts');
is(0 + $tod{'all'}{'avg_start_min'}, 500,
	'the all-kinds mean start minute is the house-zone start, rounded');
is(0 + $tod{'all'}{'count'}, 6, 'six past starts contribute to all');
is(0 + $tod{'weekday'}{'avg_start_min'}, 83, 'the weekday mean is the Monday starts');
is(0 + $tod{'weekday'}{'count'}, 4, 'four weekday starts');
is(0 + $tod{'weekend'}{'avg_start_min'}, 1335, 'the weekend mean is the Sunday starts');
is(0 + $tod{'weekend'}{'count'}, 2, 'two weekend starts');
is(0 + $tod{'monday'}{'avg_start_min'}, 83, 'monday carries the Monday starts');
is(0 + $tod{'monday'}{'count'}, 4, 'four Monday starts');
is(0 + $tod{'sunday'}{'avg_start_min'}, 1335, 'sunday carries the Sunday starts');
is(0 + $tod{'sunday'}{'count'}, 2, 'two Sunday starts');
ok(!exists $tod{'saturday'}, 'a day with no starts has no row of its own');

# A dinner at a known local minute, split by day kind.
my $din_rows = &subs::db_query(
	q{select kind, avg_start_min, count from appointments_timeofday where app = 'rollup_dinner'}
)->hashes;
my %din = map { $_->{'kind'} => $_ } @{$din_rows};
is(0 + $din{'all'}{'avg_start_min'}, 1100,
	'dinner at 18:30/18:00 local averages 18:20 (minute 1100)');
is(0 + $din{'all'}{'count'}, 3, 'all three dinners are past starts');
is(0 + $din{'weekday'}{'avg_start_min'}, 1110, 'Friday dinner is 18:30 (minute 1110)');
is(0 + $din{'weekday'}{'count'}, 1, 'one weekday dinner');
is(0 + $din{'friday'}{'avg_start_min'}, 1110, 'friday carries its own dinner row');
is(0 + $din{'friday'}{'count'}, 1, 'with the one Friday dinner');
is(0 + $din{'weekend'}{'avg_start_min'}, 1095, 'the weekend dinners average 18:15 (minute 1095)');
is(0 + $din{'weekend'}{'count'}, 2, 'two weekend dinners');

# A future appointment is in the daily aggregate but never a habit.
is(&subs::db_query(q{select count(*) as n from appointments_timeofday where app in ('rollup_ahead', 'rollup_nextyear')})->hashes->[0]->{'n'},
	0, 'a future appointment is not a time-of-day habit');
my $ahead = &subs::db_query(
	q{select day, count from appointments_daily where app = 'rollup_ahead'}
)->hashes->[0];
ok($ahead, 'next month is inside the widened daily future edge');
is(0 + ($ahead->{'count'} // 0), 1, 'and its row is counted');
my $nextyear = &subs::db_query(
	q{select day, count from appointments_daily where app = 'rollup_nextyear'}
)->hashes->[0];
is($nextyear ? $nextyear->{'day'} : undef, '2027-02-01',
	'a 2027 appointment is inside the future edge');

# ---------------------------------------------------------------- a bogus day is cleared
&subs::db_query(
	q{insert or replace into appointments_daily (day, app, type, count, total_ms) values ('3024-12-04', 'rollup_bogus', 'x', 1, 0)}
);
my $bogus = &subs::rollup_check(now => $NOW);
is($bogus->{'bogus_days'}, 1, 'check sees a bogus rollup day');
is($bogus->{'stale'}, 1, 'and calls the rollup stale');
my $rebuilt = &subs::rollup_refresh(full => 1, now => $NOW);
ok($rebuilt->{'ok'}, 'the full rebuild succeeds') or diag($rebuilt->{'error'} || '');
ok($rebuilt->{'skipped'} >= 2, 'the rebuild reports the skipped rows');
is(&subs::db_query(q{select count(*) as n from appointments_daily where day like '3024%'})->hashes->[0]->{'n'},
	0, '--full removes the bogus day');
is(&subs::rollup_check(now => $NOW)->{'stale'}, 0, 'and the check is fresh again');

# ---------------------------------------------------------------- --full is idempotent
my $tod_rebuilt = &subs::db_query(
	q{select app, kind, avg_start_min, count, first_ts, last_ts from appointments_timeofday}
	. q{ order by app, kind}
)->hashes;
my $full_twice = &subs::rollup_refresh(full => 1, now => $NOW);
ok($full_twice->{'ok'}, 'a second full rebuild succeeds') or diag($full_twice->{'error'} || '');
my $tod_twice = &subs::db_query(
	q{select app, kind, avg_start_min, count, first_ts, last_ts from appointments_timeofday}
	. q{ order by app, kind}
)->hashes;
is_deeply($tod_twice, $tod_rebuilt, '--full leaves the time-of-day rollup unchanged');
my $daily_twice = &subs::db_query(
	q{select day, app, type, count, total_ms, first_ts, last_ts from appointments_daily}
	. q{ where app = 'rollup_fixture' order by day, type}
)->hashes;
is_deeply($daily_twice, $daily, '--full leaves the daily rollup unchanged');

# ---------------------------------------------------------------- idempotent re-run
my $second = &subs::rollup_refresh(days => 2, now => $NOW);
ok($second->{'ok'}, 'the incremental refresh succeeds') or diag($second->{'error'} || '');
is($second->{'days'}, 2, 'it re-aggregates the two requested house days');
my $again = &subs::db_query(
	q{select day, app, type, count, total_ms, first_ts, last_ts from appointments_daily}
	. q{ where app = 'rollup_fixture' order by day, type}
)->hashes;
is_deeply($again, $daily, 'a re-run replaces the rows rather than duplicating them');

# ---------------------------------------------------------------- DataQuery reads it
{
	# The catalogue caches the table list for the process; it was read before the
	# fixture table existed.
	$subs::DATA_CATALOG_TABLES = undef;
	%subs::DATA_CATALOG_TABLE_SET = ();
	%subs::DATA_CATALOG_COLUMNS = ();
	%subs::DATA_CATALOG_TABLE = ();
}
my $sum = &subs::data_query_run({
	table  => 'appointments_daily',
	metric => 'sum',
	column => 'total_ms',
	filters => [ { column => 'app', op => '=', value => 'rollup_fixture' } ],
	group  => ['day'],
	order  => { column => 'day', dir => 'asc' },
});
is($sum->{'ok'}, 1, 'a duration sum over appointments_daily runs') or diag($sum->{'error'} || '');
my %sum = map { $_->{'day'} => 0 + $_->{'sum_total_ms'} } @{ $sum->{'rows'} || [] };
is($sum{'2026-03-01'}, 0,       'DataQuery sees the quiet day');
is($sum{'2026-03-02'}, 390_000, 'and the day with both stopped groups');

# ---------------------------------------------------------------- a deleted row drops out
&subs::db_query(
	'delete from appointments where app = ? and cast(timestamp as integer) = ?',
	'rollup_fixture', $D
);
my $third = &subs::rollup_refresh(days => 2, now => $NOW);
ok($third->{'ok'}, 'the refresh after a delete succeeds');
my $walk02 = &subs::db_query(
	q{select count, total_ms from appointments_daily}
	. q{ where day = '2026-03-02' and app = 'rollup_fixture' and type = 'walk'}
)->hashes->[0];
is(0 + $walk02->{'count'},    2, 'the deleted row leaves the count');
is(0 + $walk02->{'total_ms'}, 0, 'and leaves the duration sum');

# ---------------------------------------------------------------- the tick calls it
my $refreshed = 0;
my $tick_ok;
{
	local *subs::rollup_refresh = sub { $refreshed++; return { ok => 1, days => 2, rows => 1 } };
	local *subs::jawncode_tick_due = sub { return 1 };
	local *subs::ai_house_dispatcher = sub { return 'machine' };
	local *subs::ai_house_me = sub { return 'machine' };
	local *subs::minion_grabber = sub { return bless {}, 'FakeMinion' };
	local *subs::jawncode_tick_context = sub { return {} };
	local *subs::jawncode_vm_tick = sub { return { ok => 1, now => 123 } };
	local *subs::_jawncode_tick_mark_last = sub { return 1 };
	$tick_ok = &subs::jawncode_tick_run(now => 123);
}
is($refreshed, 1, 'the tick asks for one rollup refresh');
ok($tick_ok, 'and the tick completes');

my $failed_refresh = 0;
my $tick_survives;
{
	local *subs::rollup_refresh = sub { $failed_refresh++; die "rollup exploded\n" };
	local *subs::jawncode_tick_due = sub { return 1 };
	local *subs::ai_house_dispatcher = sub { return 'machine' };
	local *subs::ai_house_me = sub { return 'machine' };
	local *subs::minion_grabber = sub { return bless {}, 'FakeMinion' };
	local *subs::jawncode_tick_context = sub { return {} };
	local *subs::jawncode_vm_tick = sub { return { ok => 1, now => 123 } };
	local *subs::_jawncode_tick_mark_last = sub { return 1 };
	$tick_survives = &subs::jawncode_tick_run(now => 123);
}
is($failed_refresh, 1, 'the tick attempted the refresh');
ok($tick_survives, 'a rollup failure does not fail the tick');

# ---------------------------------------------------------------- the script
sub run_script {
	my (@args) = @_;
	my $err = gensym;
	my $pid = open3(my $in, my $out, $err, $^X, root() . '/scripts/rollup_refresh.pl', @args);
	close $in;
	my $stdout = do { local $/; <$out> };
	my $stderr = do { local $/; <$err> };
	waitpid($pid, 0);
	my $rc = $? >> 8;
	return ($rc, (defined $stdout ? $stdout : '') . (defined $stderr ? $stderr : ''));
}

my ($help_rc, $help_out) = run_script('--help');
is($help_rc, 0, 'rollup_refresh.pl --help exits 0');
like($help_out, qr/usage: rollup_refresh/, 'and prints its usage');

my ($bad_rc) = run_script('--days', '0');
is($bad_rc, 2, '--days 0 is a usage error');

done_testing();

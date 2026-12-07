# tests-for: lib/JawnOS/Domain/Rollup.pm scripts/rollup_refresh.pl lib/JawnOS/Domain/JawncodeTick.pm lib/JawnOS/Domain/Loader.pm database/schema.sql lib/JawnOS/Domain/Migrations.pm
# covers:    the daily appointment rollup: an existing database gets the table
#            and its unique index from update_database, a full refresh buckets
#            appointments by the HOUSE zone day (not the box's UTC day), count
#            includes every row while total_ms sums only max(0, stop - start), a
#            second pass replaces rather than duplicates, a deleted row drops out
#            on the next refresh, DataQuery reads the aggregate by day, and the
#            jawncode tick calls the refresh once without letting a failure fail
#            the tick. Also pins the schema file and the script's usage exit.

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

# ---------------------------------------------------------------- an existing database
&subs::db_query('drop table if exists appointments_daily');
ok(!&subs::db_query(q{select 1 from sqlite_master where type = 'table' and name = 'appointments_daily'})->hashes->[0],
	'the fixture starts without appointments_daily');

# Make update_database run: the version guard would otherwise skip this house.
&subs::setting_setter({ app => '__president', setting => 'schema_version', value => 'rollup-test' });
eval { &subs::update_database({}) };
ok(&subs::db_query(q{select 1 from sqlite_master where type = 'table' and name = 'appointments_daily'})->hashes->[0],
	'update_database creates appointments_daily on an existing database') or diag($@ || '');
ok(&subs::db_query(q{select 1 from sqlite_master where type = 'index' and name = 'idx1_appointments_daily'})->hashes->[0],
	'update_database creates the unique index');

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

&subs::db_query(q{delete from appointments where app = 'rollup_fixture'});
&subs::db_query(q{delete from appointments_daily where app = 'rollup_fixture'});
&subs::db_query(q{delete from settings where app = '__president' and setting = 'rollup_ready'});
for my $row (
	[ 'rollup_fixture', $A, 'walk', undef ],
	[ 'rollup_fixture', $B, 'walk', undef ],
	[ 'rollup_fixture', $C, 'walk', undef ],
	[ 'rollup_fixture', $D, 'walk', $D_STOP ],
	[ 'rollup_fixture', $E, 'walk', $E_STOP ],
	[ 'rollup_fixture', $G, 'run',  $G_STOP ],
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

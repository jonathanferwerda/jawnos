# tests-for: lib/JawnOS/Domain/DataCatalog.pm lib/JawnOS/Domain/Loader.pm
# covers:    the read-only semantic catalogue: the live table list, a table's
#            columns/indexes/foreign keys from PRAGMA (never a row or a count),
#            the house-word synonym search, and the privacy/time/unit hints on a
#            column. Unknown names are refused, and every helper is registered
#            in the domain loader (t/91 pins the map too).

use strict;
use warnings;
use utf8;

use FindBin;
use lib "$FindBin::Bin/lib", "t/lib";
use Test::More;
use JawnOSTest;

# --------------------------------------------------------------- tables
my $tables = &subs::data_catalog_tables();
is( ref $tables, 'ARRAY', 'data_catalog_tables returns an arrayref' );
ok( scalar @$tables > 0, 'the live schema has tables' );
is_deeply( $tables, [ sort @$tables ], 'the table list is sorted' );
ok( !grep( { m{^sqlite_} } @$tables ), 'SQLite bookkeeping tables are left out' );
ok( ( grep { $_ eq 'appointments' } @$tables ), 'appointments is catalogued' );
ok( ( grep { $_ eq 'settings' } @$tables ), 'settings is catalogued' );

# --------------------------------------------------------------- one table
my $appt = &subs::data_catalog_table('appointments');
is( ref $appt, 'HASH', 'data_catalog_table returns a table spec' );
is( $appt->{'name'}, 'appointments', 'the spec names the table' );

my ($timestamp) = grep { $_->{'name'} eq 'timestamp' } @{ $appt->{'columns'} };
ok( $timestamp, 'appointments has its timestamp column' );
is( $timestamp->{'type'}, 'VARCHAR(25)', 'the column carries its declared type' );
ok( exists $timestamp->{'notnull'} && exists $timestamp->{'pk'}, 'the column has notnull and pk flags' );

my ($idx) = grep { $_->{'name'} eq 'idx2_appts' } @{ $appt->{'indexes'} };
ok( $idx, 'appointments has its idx2_appts index' );
is_deeply( $idx->{'columns'}, [ 'app', 'timestamp' ], 'the index reports its columns in order' );
ok( !$idx->{'unique'}, 'idx2_appts is not unique' );

is_deeply( $appt->{'foreign_keys'}, [], 'appointments has no foreign keys' );
is_deeply( &subs::data_catalog_table('appointments'), $appt, 'the PRAGMA result is cached per table' );

# A caller's string never reaches SQL: anything not in sqlite_master is refused.
ok( !defined &subs::data_catalog_table('not_a_table'), 'an unknown table is refused' );
ok( !defined &subs::data_catalog_table('appointments; drop table appointments'),
	'a suspicious name is refused, not interpolated' );
ok( !defined &subs::data_catalog_table(undef), 'an undefined table is refused' );

# --------------------------------------------------------------- search
my $person = &subs::data_catalog_search('person');
is( ref $person, 'ARRAY', 'data_catalog_search returns an arrayref' );
ok( scalar @$person > 0, 'the person search finds something' );
is( $person->[0]->{'table'}, 'people', 'the canonical table for "person" ranks first' );
is( $person->[0]->{'match'}, 'synonym', 'the hit says it was a house synonym' );
ok( exists $person->[0]->{'column'} && exists $person->[0]->{'score'},
	'a search row carries table, column and score' );

my %calendar = map { $_->{'table'} => 1 } @{ &subs::data_catalog_search('calendar') };
ok( $calendar{'appointments'}, '"calendar" finds appointments through the synonym map' );

my %money = map { $_->{'table'} => 1 } @{ &subs::data_catalog_search('money') };
ok( $money{'appointments'}, '"money" finds appointments' );

my $appointment = &subs::data_catalog_search('appointment');
is( $appointment->[0]->{'table'}, 'appointments',
	'"appointment" ranks the house table over appointment_log' );
my $device = &subs::data_catalog_search('device');
is( $device->[0]->{'table'}, 'devices',
	'"device" ranks devices over device_requests' );

my $ranked = &subs::data_catalog_search('timestamp');
is( ref $ranked, 'ARRAY', 'a column search returns rows' );
is_deeply( [ map { $_->{'score'} } @$ranked ],
	[ sort { $b <=> $a } map { $_->{'score'} } @$ranked ], 'search results are ranked high to low' );

is_deeply( &subs::data_catalog_search(''), [], 'an empty search returns no rows' );

# --------------------------------------------------------------- one column
my $ts = &subs::data_catalog_column('appointments', 'timestamp');
is( ref $ts, 'HASH', 'data_catalog_column returns a spec' );
is( $ts->{'time'}, 'epoch_ms', 'a timestamp is an epoch-millisecond instant' );
is( $ts->{'privacy'}, 'house', 'an ordinary appointment column is house-level' );

my $duration = &subs::data_catalog_column('appointments', 'duration');
is( $duration->{'time'}, 'duration', 'a duration has duration semantics' );
is( $duration->{'unit'}, 'ms', 'a duration is milliseconds' );

my $total = &subs::data_catalog_column('appointments', 'total');
is( $total->{'unit'}, 'dollars', 'money is decimal currency units' );
is( $total->{'privacy'}, 'private', 'money is private' );

is( &subs::data_catalog_column('credentials', 'payload')->{'privacy'},
	'private', 'a secret column is private' );
is( &subs::data_catalog_column('continent', 'latitude')->{'privacy'},
	'private', 'a location fix is private' );
is( &subs::data_catalog_column('people', 'name')->{'privacy'},
	'private', 'the people table is private' );
is( &subs::data_catalog_column('option', 'name')->{'privacy'},
	'public', 'catalogue content can be public' );

ok( !defined &subs::data_catalog_column('appointments', 'no_such_column'),
	'an unknown column is refused' );
ok( !defined &subs::data_catalog_column('not_a_table', 'timestamp'),
	'a column on an unknown table is refused' );

done_testing();

# tests-for: lib/JawnOS/Domain/Backup.pm
#
# A house-wide settings row (`device = 'all'`) must be able to start a sync even
# when its app is otherwise protected/local. The 06:00 QA nightly choice is one:
# a phone saves where the night runs, and the table must hear it before 06:00,
# not whenever some unrelated appointment happens to pull a snapshot.
#
# The durable digest is the trigger, and the band map reads the same WHERE, so a
# row that moves the digest is also the row the next pull can localise. Both
# halves are pinned here against a throwaway database.
use strict;
use warnings;

use FindBin;
use lib "$FindBin::Bin/../lib", "$FindBin::Bin/lib", "t/lib";
use Test::More;
use File::Temp qw(tempdir);
use File::Slurp qw(read_file);
use DBI;

# The protected list lives in perl/gb/01_state_and_defaults.pl, which needs the
# whole app to load. Read just the list so this standalone test sees the same
# app exclusion the manager does (cards among them).
my $gb_source = read_file("$FindBin::Bin/../perl/gb/01_state_and_defaults.pl");
my (undef, $protected_list) = $gb_source =~ /our \@protected = qw(.)([^\n]*?)\1/;
{
	no warnings 'once';
	@gb::protected = split ' ', ($protected_list // '');
}

require JawnOS::Domain::Backup;
require JawnOS::Domain::Loader;

my $where = subs::durable_settings_where();
like($where, qr/device = 'all'/, 'the durable WHERE admits house-wide rows');
like($where, qr/app not in/, 'the per-device app exclusion is still there');
like($where, qr/app = 'cards' and setting in \('mode','variant'\)/,
	'the cards mode/variant rows are triggers on a protected app');

# A rotation's marker, its progress cursor and its last-completed record belong
# to the machine doing the re-seal, not to the house.
ok(!subs::setting_house_row_shared('__president', 'rotation_pending', 'all'),
	'a rotation marker is this machine\'s own, even when it wears a house row');
ok(!subs::setting_house_row_shared('__president', 'rotation_progress', 'all'),
	'and so is the cursor its walk resumes from');
ok(!subs::setting_house_row_shared('__president', 'rotation_last', 'all'),
	'and the record of the last rotation this machine finished');
like($where, qr/setting not in \([^)]*'rotation_pending'/,
	'the durable WHERE leaves the rotation rows to their own machine');

# The merge refuses the write times the 2026-11-21 backfill collapsed ~25k rows
# onto: they are newer than the true times, so trusting one re-stamps a repaired
# machine and keeps a 25k-row hour in motion.
ok( subs::settings_time_backfilled('1795299699000'), 'the bulk stamp is refused as a live write' );
ok( subs::settings_time_backfilled('1795304127000'), 'and the incident stamp' );
ok( !subs::settings_time_backfilled('1795387000000'), 'a live stamp is not' );
ok( !subs::settings_time_backfilled(undef), 'and neither is a missing one' );

# The appointment bulk stamps (2026-11): a row wearing one is newer than its own
# `ost`, so the merge rewrites it instead of letting it overwrite a restored
# time and flip the same rows back.
ok( subs::appointment_time_bulk('1795304127000'), 'the appointment incident stamp is a bulk write' );
ok( subs::appointment_time_bulk('1782489834918'), 'and the June stamp the Laptop kept' );
ok( !subs::appointment_time_bulk('1795387000000'), 'a live appointment stamp is not' );
ok( !subs::appointment_time_bulk(undef), 'and a missing one is not either' );

my $dir = tempdir(CLEANUP => 1);
my $db  = "$dir/jawnos.db";
my $dbh = DBI->connect("dbi:SQLite:dbname=$db", '', '',
	{ RaiseError => 1, PrintError => 0 });
$dbh->do('create table settings (app text, setting text, device text, value text, server_time text)');

my @rows = (
	# the house rows that must count
	[ '__president', 'qa_nightly_device', 'all',   'abc', '1000' ],
	[ 'home',        'budget',            'all',   '1',   '1000' ],
	[ 'me',          'warranty',          'all',   '1',   '1000' ],
	[ 'misc',        'language',          'all',   'en',  '1000' ],
	# a per-device copy of the same choice is not house data
	[ '__president', 'qa_nightly_device', 'phone', 'abc', '1000' ],
	[ '__president', 'open_tabs',         'phone', 'x',   '1000' ],
	# named local churn stays out even when it claims to be house-wide
	[ '__president', 'remote_backup_lock', 'all',  'x',   '1000' ],
	[ '__president', 'open_tabs',          'all',  'x',   '1000' ],
	# the cards choices that are allowed to sync, and the app's local state
	[ 'cards',       'mode',               'phone', 'day', '1000' ],
	[ 'cards',       'variant',            'phone', 'solitaire', '1000' ],
	[ 'cards',       'day',                'all',   '[]',  '1000' ],
	[ 'cards',       'errors',             'phone', 'x',   '1000' ],
	[ 'cards',       'solitaire_bank',     'phone', '500', '1000' ],
);
for my $r (@rows) {
	$dbh->do('insert into settings (app, setting, device, value, server_time) values (?,?,?,?,?)', undef, @{$r});
}

sub count_where {
	my ($sql) = @_;
	return $dbh->selectrow_array("select count(*) from settings where $sql");
}
sub digest {
	my ($sql) = @_;
	my $row = $dbh->selectrow_hashref(
		"select count(*) as c, coalesce(sum(cast(server_time as integer)),0) as s,"
		. " coalesce(max(server_time),0) as m from settings where $sql");
	return join ':', map { $row->{$_} } qw(c s m);
}

# The merge and the digest must agree on the same row: a row
# setting_house_row_shared accepts is a row the durable WHERE admits, and one it
# refuses is not. Read the WHERE against a synthetic row, not the fixture, so a
# candidate that is not in the table still answers.
sub where_admits {
	my ($app, $setting, $device) = @_;
	my $ok = $dbh->selectrow_array(
		"select case when ($where) then 1 else 0 end from (select ? as app, ? as setting, ? as device)",
		undef, $app, $setting, $device);
	return $ok ? 1 : 0;
}

is(count_where($where), 7, 'the house rows and the allowed cards rows count, the local rows do not');

for my $case (
	[ '__president', 'qa_nightly_device', 'all',   1, 'a shared house row' ],
	[ '__president', 'open_tabs',         'all',   0, 'a named local row' ],
	[ '__president', 'remote_backup_lock', 'all',  0, 'a remote_* row' ],
	[ 'junderground', 'handle',           'all',   0, 'the junderground handle' ],
	[ 'misc',        'photo_location',    'all',   0, 'a folder location' ],
	[ '__president', 'qa_nightly_device', 'phone', 0, 'a per-device copy' ],
) {
	my ($app, $setting, $device, $want, $label) = @{$case};
	is(subs::setting_house_row_shared($app, $setting, $device) ? 1 : 0, $want,
		"the merge agrees on $label");
	is(where_admits($app, $setting, $device), $want,
		"and the WHERE counts $label the same way");
}

my $house = 'app = \'__president\' and setting = \'qa_nightly_device\' and device = \'all\'';
my $local = 'app = \'__president\' and setting = \'qa_nightly_device\' and device = \'phone\'';
my $before = digest($where);

$dbh->do("update settings set server_time = '2000' where $house");
my $after = digest($where);
isnt($after, $before, 'changing the house choice moves the sync digest');

$before = digest($where);
$dbh->do("update settings set server_time = '3000' where $local");
is(digest($where), $before, 'a per-device copy alone does not start a pull');

$dbh->do("update settings set server_time = '4000' where app = '__president' and setting = 'remote_backup_lock'");
is(digest($where), $before, 'a named local row stays out of the trigger');

$before = digest($where);
$dbh->do("update settings set server_time = '5000' where app = 'cards' and setting = 'mode'");
isnt(digest($where), $before, 'changing the cards mode starts a pull');

$before = digest($where);
$dbh->do("update settings set server_time = '6000' where app = 'cards' and setting = 'errors'");
is(digest($where), $before, 'cards errors stay out of the trigger');

$before = digest($where);
$dbh->do("update settings set server_time = '7000' where app = 'cards' and setting = 'solitaire_bank'");
is(digest($where), $before, 'the cards bank stays out of the trigger');

$dbh->disconnect;
done_testing();

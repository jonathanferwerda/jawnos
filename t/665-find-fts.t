# tests-for: lib/JawnOS/Manager/Part01.pm database/schema.sql lib/JawnOS/Domain/Migrations.pm scripts/find_fts_backfill.pl
# covers:    the Guide find's FTS5 path over appointments: a note/file match,
#            update and delete reflected by the triggers, a private row still
#            hidden without the unlock, the LIKE fallback when the index is
#            absent, and the schema/migration/backfill declarations.

use strict;
use warnings;
use utf8;

use FindBin;
use lib "$FindBin::Bin/lib", "t/lib";
use Test::More;
use JawnOSTest;
use File::Temp qw(tempdir);
use File::Slurp qw(read_file);
use DBI;

my $root = root();

# Exercise the trigger-free DAL maintenance path the shipped default uses
# (legacy_fts_trigger_free: absent means on; explicit 0 rolls back to triggers).
local $ENV{JAWNOS_FTS_TRIGGER_FREE} = '1';

require "$root/lib/JawnOS/Manager/Part01.pm";

# --- the schema, the migration and the ops tool say the same thing -----------
my $schema = read_file("$root/database/schema.sql");
like($schema, qr/CREATE VIRTUAL TABLE IF NOT EXISTS appointments_fts USING fts5\(app, file, notes, content='appointments', content_rowid='rowid'\)/,
	'schema.sql declares the external-content FTS table over app/file/notes'
);
unlike($schema, qr/CREATE TRIGGER IF NOT EXISTS appointments_fts_ai AFTER INSERT ON appointments/,
	'schema.sql carries no legacy insert trigger (the DAL maintains the index)');
unlike($schema, qr/CREATE TRIGGER IF NOT EXISTS appointments_fts_ad AFTER DELETE ON appointments/,
	'schema.sql carries no legacy delete trigger');
unlike($schema, qr/CREATE TRIGGER IF NOT EXISTS appointments_fts_au AFTER UPDATE ON appointments/,
	'schema.sql carries no legacy update trigger');

my $migrations = read_file("$root/lib/JawnOS/Domain/Migrations.pm");
like($migrations, qr/CREATE VIRTUAL TABLE IF NOT EXISTS appointments_fts USING fts5/s,
	'an existing house gains the FTS table by migration');
like($migrations, qr/appointments_fts_ai AFTER INSERT ON appointments/s,
	'and keeps the legacy trigger DDL for an explicit rollback');
like($migrations, qr/appointments_fts_ai appointments_fts_ad appointments_fts_au/,
	'and the guarded trigger-free drop list');
like($migrations, qr/DROP TRIGGER IF EXISTS \$t/,
	'the trigger-free default drops the old triggers');
like($migrations, qr/values\('rebuild'\)/,
	'and the one-time rebuild backfill');
like($migrations, qr/find_fts_ready/,
	'guarded by a marker, so a later version does not rebuild every pass');
like($migrations, qr/find_fts_trigger_free_ready/,
	'and a one-time trigger-free switch marker');
like($migrations, qr/legacy_fts_trigger_free/,
	'gated by the legacy_fts_trigger_free switch (default on)');

# --- a fixture database, shaped like the reads help_search makes ------------
my $dir = tempdir(CLEANUP => 1);
mkdir "$dir/database" or die "mkdir fixture database: $!";
my $db_file = "$dir/database/jawnos.db";
my $dbh = DBI->connect("dbi:SQLite:dbname=$db_file", '', '', { RaiseError => 1, PrintError => 0 });
$dbh->do(q{
	create table appointments (
		app text, uuid text, file text, notes text, timestamp text, server_time text,
		project text, club text, account text, vendor text, measures text
	)
});
$dbh->do("create virtual table appointments_fts using fts5(app, file, notes, content='appointments', content_rowid='rowid')");
# No SQL triggers: the DAL maintains appointments_fts (trigger-free default).

my $now = 1_800_000_000_000;
my @rows = (
	# a note and a file name that both say receipt
	[ 'notes',    'u1', '[{"name":"tax_receipt.pdf"}]', 'paid the tax bill',        $now - 10_000 ],
	# a private row with the same word: hidden unless this screen is unlocked
	[ 'private',  'u2', '[]',                                   'secret receipt',         $now - 5_000 ],
	[ 'calendar', 'u3', '[]',                                   'dentist appointment',    $now - 3_000 ],
);
for my $r ( @rows ) {
	$dbh->do(
		'insert into appointments (app, uuid, file, notes, timestamp) values (?,?,?,?,?)',
		undef, @$r,
	);
}
$dbh->do(q{insert into appointments_fts(appointments_fts) values('rebuild')});
$dbh->disconnect;
ok(-s $db_file > 5000, 'the fixture database is a real file the app will open');

# Point the app's own reader at the fixture. JawnOSTest already built a sandbox
# install; install_dir is the knob database_path resolves through.
$subs::install_dir = $dir;

my @base = (
	q{select count(*) from appointments},
	q{select count(*) from appointments_fts where appointments_fts match '"receipt"'},
);
my ($rows_now, $receipts) = map { &subs::db_query($_)->hashes->[0]->{'count(*)'} } @base;
is($rows_now, 3, 'the fixture has its three rows');
is($receipts, 2, 'and the trigger-free rebuild filled the index');

# The parts help_search reaches that this file does not load or that need the
# screen's own state. Visibility is returned as "shown"; the private-construct
# rule is the one under test.
{
	no warnings 'redefine';
	no warnings 'once';
	local *Manager::help_app_visible = sub { return 1 };
	local *Manager::search_measure_matches = sub { return ([], 0) };
	local *subs::rightNow = sub { return $now };
	local *subs::private_reachable_now = sub { return 0 };
	local *subs::private_revealed = sub { return 0 };
	local *subs::app_private_now = sub { return 0 };
	local *subs::appointment_private_now = sub {
		return (($_[0]->{'app'} // '') eq 'private') ? 1 : 0;
	};

	# --- a note/file match is found through MATCH ------------------------------
	{
		my $r = Manager::help_search('receipt');
		is($r->{'count'}, 1, 'receipt finds the visible row');
		is_deeply($r->{'files'}, ['tax_receipt.pdf'], 'and names the file the row carries');
		is($r->{'private_locked'}, 1, 'the private row is counted as locked, not shown');
		ok(!grep({ ($_->{'app'} // '') eq 'private' } @{ $r->{'apps'} }),
			'the private app is not named without the unlock');
	}

	{
		my $r = Manager::help_search('dentist');
		is($r->{'count'}, 1, 'a note-only word finds its row');
		is($r->{'apps'}->[0]->{'app'}, 'calendar', 'and names its app');
	}

	# --- an update is maintained by the DAL (no SQL trigger) -----------------
	ok(&subs::db_update('appointments', { file => '[]', notes => 'paid the water bill' }, { uuid => 'u1' }),
		'the trigger-free DAL update succeeds');
	{
		my $r = Manager::help_search('water');
		is($r->{'count'}, 1, 'the updated note is found');
		is($r->{'apps'}->[0]->{'app'}, 'notes', 'under the same app');
	}
	{
		my $r = Manager::help_search('receipt');
		is($r->{'count'}, 0, 'the replaced word no longer matches the visible row');
		is($r->{'private_locked'}, 1, 'the private row is still the only receipt');
	}

	# --- a delete is maintained by the DAL (no SQL trigger) ------------------
	ok(&subs::db_delete('appointments', { uuid => 'u1' }), 'the trigger-free DAL delete succeeds');
	{
		my $r = Manager::help_search('water');
		is($r->{'count'}, 0, 'a deleted row stops matching');
		is_deeply($r->{'files'}, [], 'and names no file');
	}

	# --- a missing FTS table falls back to the LIKE scan ----------------------
	&subs::db_query('drop table appointments_fts');
	{
		my $r = Manager::help_search('dentist');
		is($r->{'count'}, 1, 'without the index the LIKE scan still finds the row');
		is($r->{'apps'}->[0]->{'app'}, 'calendar', 'and names its app');
	}
}

# --- the ops tool builds a database that predates the index ----------------
my $plain_dir = tempdir(CLEANUP => 1);
my $plain_db = "$plain_dir/plain.db";
my $plain = DBI->connect("dbi:SQLite:dbname=$plain_db", '', '', { RaiseError => 1, PrintError => 0 });
$plain->do('create table appointments (app text, file text, notes text, timestamp text, uuid text)');
$plain->do(
	'insert into appointments (app, file, notes, timestamp, uuid) values (?,?,?,?,?)',
	undef, 'notes', '[{"name":"tax_receipt.pdf"}]', 'paid the tax bill', '1', 'u1',
);
$plain->disconnect;

my $script = "$root/scripts/find_fts_backfill.pl";
isnt(system($^X, $script, '--db', $plain_db, '--check', '--quiet'), 0,
	'--check exits non-zero when the FTS table is missing');
is(system($^X, $script, '--db', $plain_db, '--quiet'), 0,
	'the tool builds a trigger-free index by default');
is(system($^X, $script, '--db', $plain_db, '--check', '--quiet'), 0,
	'--check then passes with no legacy triggers');
is(system($^X, $script, '--db', $plain_db, '--trigger-free', '--quiet'), 0,
	'--trigger-free stays accepted as the explicit default');
is(system($^X, $script, '--db', $plain_db, '--with-triggers', '--quiet'), 0,
	'--with-triggers rolls back to the legacy triggers');
{
	my $dbh = DBI->connect("dbi:SQLite:dbname=$plain_db", '', '', { RaiseError => 1, PrintError => 0 });
	my @t = @{ $dbh->selectcol_arrayref(q{select name from sqlite_master where type = 'trigger' and name like 'appointments_fts_%'}) || [] };
	is(scalar @t, 3, '--with-triggers restores the three legacy triggers');
	$dbh->disconnect;
}
isnt(system($^X, $script, '--db', $plain_db, '--check', '--quiet'), 0,
	'--check (trigger-free default) flags legacy triggers still present');
is(system($^X, $script, '--db', $plain_db, '--check', '--with-triggers', '--quiet'), 0,
	'--check --with-triggers accepts the legacy triggers');
is(system($^X, $script, '--db', $plain_db, '--rebuild', '--quiet'), 0,
	'--rebuild forces a fresh index and drops the legacy triggers');
{
	my $dbh = DBI->connect("dbi:SQLite:dbname=$plain_db", '', '', { RaiseError => 1, PrintError => 0 });
	my $hit = $dbh->selectrow_array(q{select count(*) from appointments_fts where appointments_fts match '"tax"'});
	is($hit, 1, 'the rebuilt index answers the search');
	my ($n) = $dbh->selectrow_array(q{select count(*) from sqlite_master where type = 'trigger' and name in ('appointments_fts_ai','appointments_fts_ad','appointments_fts_au')});
	is($n, 0, 'the default run leaves no legacy triggers');
	$dbh->disconnect;
}

# --- the guarded boot migration drops the legacy triggers (trigger-free default) ---
{
	local $subs::install_dir = JawnOSTest::sandbox();
	$gb::database_holder = {};
	subs::preload('update_database');
	# update_database runs once per code version; make it run again for each
	# switch below by making the recorded version stale.
	my $rerun = sub {
		subs::setting_setter({ app => '__president', setting => 'schema_version', value => 'test-trigger-switch' });
		subs::update_database({});
	};
	subs::db_query(q{CREATE VIRTUAL TABLE IF NOT EXISTS appointments_fts USING fts5(app, file, notes, content='appointments', content_rowid='rowid')});
	for my $t (
		q{CREATE TRIGGER IF NOT EXISTS appointments_fts_ai AFTER INSERT ON appointments BEGIN INSERT INTO appointments_fts(rowid, app, file, notes) VALUES (new.rowid, new.app, new.file, new.notes); END},
		q{CREATE TRIGGER IF NOT EXISTS appointments_fts_ad AFTER DELETE ON appointments BEGIN INSERT INTO appointments_fts(appointments_fts, rowid, app, file, notes) VALUES ('delete', old.rowid, old.app, old.file, old.notes); END},
		q{CREATE TRIGGER IF NOT EXISTS appointments_fts_au AFTER UPDATE ON appointments BEGIN INSERT INTO appointments_fts(appointments_fts, rowid, app, file, notes) VALUES ('delete', old.rowid, old.app, old.file, old.notes); INSERT INTO appointments_fts(rowid, app, file, notes) VALUES (new.rowid, new.app, new.file, new.notes); END},
	) {
		subs::db_query($t);
	}
	my $triggers = sub {
		my $q = subs::db_query(q{select count(*) as c from sqlite_master where type = 'trigger' and name in ('appointments_fts_ai','appointments_fts_ad','appointments_fts_au')});
		return $q ? $q->hashes->[0]->{'c'} : -1;
	};
	is($triggers->(), 3, 'the old-house fixture starts with the three legacy triggers');
	$rerun->();
	is($triggers->(), 0, 'the boot migration drops the legacy triggers on the trigger-free default');
	is(subs::setting_grabber({ app => '__president', setting => 'find_fts_trigger_free_ready' }), 1,
		'and records the one-time trigger-free switch marker');
	ok(subs::db_insert('appointments', {
		app => 'notes', uuid => 'mig1', file => '[]', notes => 'migration maintained row',
		timestamp => '1800000000000', server_time => '1800000000000',
	}), 'a write after the trigger drop succeeds');
	my $q = subs::db_query(q{select count(*) as c from appointments_fts where appointments_fts match '"migration"'});
	is($q ? $q->hashes->[0]->{'c'} : -1, 1, 'and the DAL kept the index current for the new row');
	{
		local $ENV{JAWNOS_FTS_TRIGGER_FREE} = '0';
		$rerun->();
	}
	is($triggers->(), 3, 'an explicit legacy rollback recreates the triggers');
	$rerun->();
	is($triggers->(), 0, 'and the trigger-free default drops them again');
}

done_testing();

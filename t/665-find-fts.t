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

require "$root/lib/JawnOS/Manager/Part01.pm";

# --- the schema, the migration and the ops tool say the same thing -----------
my $schema = read_file("$root/database/schema.sql");
like(
	$schema,
	qr/CREATE VIRTUAL TABLE IF NOT EXISTS appointments_fts USING fts5\(app, file, notes, content='appointments', content_rowid='rowid'\)/,
	'schema.sql declares the external-content FTS table over app/file/notes'
);
like($schema, qr/CREATE TRIGGER IF NOT EXISTS appointments_fts_ai AFTER INSERT ON appointments/,
	'schema.sql keeps the index on insert');
like($schema, qr/CREATE TRIGGER IF NOT EXISTS appointments_fts_ad AFTER DELETE ON appointments/,
	'schema.sql keeps the index on delete');
like($schema, qr/CREATE TRIGGER IF NOT EXISTS appointments_fts_au AFTER UPDATE ON appointments/,
	'schema.sql keeps the index on update');

my $migrations = read_file("$root/lib/JawnOS/Domain/Migrations.pm");
like($migrations, qr/CREATE VIRTUAL TABLE IF NOT EXISTS appointments_fts USING fts5/s,
	'an existing house gains the FTS table by migration');
like($migrations, qr/appointments_fts_ai AFTER INSERT ON appointments/s,
	'and the insert trigger');
like($migrations, qr/values\('rebuild'\)/,
	'and the one-time rebuild backfill');
like($migrations, qr/find_fts_ready/,
	'guarded by a marker, so a later version does not rebuild every pass');

# --- a fixture database, shaped like the reads help_search makes ------------
my $dir = tempdir(CLEANUP => 1);
mkdir "$dir/database" or die "mkdir fixture database: $!";
my $db_file = "$dir/database/jawnos.db";
my $dbh = DBI->connect("dbi:SQLite:dbname=$db_file", '', '', { RaiseError => 1, PrintError => 0 });
$dbh->do(q{
	create table appointments (
		app text, uuid text, file text, notes text, timestamp text,
		project text, club text, account text, vendor text, measures text
	)
});
$dbh->do("create virtual table appointments_fts using fts5(app, file, notes, content='appointments', content_rowid='rowid')");
$dbh->do(q{create trigger appointments_fts_ai AFTER INSERT ON appointments BEGIN INSERT INTO appointments_fts(rowid, app, file, notes) VALUES (new.rowid, new.app, new.file, new.notes); END});
$dbh->do(q{create trigger appointments_fts_ad AFTER DELETE ON appointments BEGIN INSERT INTO appointments_fts(appointments_fts, rowid, app, file, notes) VALUES ('delete', old.rowid, old.app, old.file, old.notes); END});
$dbh->do(q{create trigger appointments_fts_au AFTER UPDATE ON appointments BEGIN INSERT INTO appointments_fts(appointments_fts, rowid, app, file, notes) VALUES ('delete', old.rowid, old.app, old.file, old.notes); INSERT INTO appointments_fts(rowid, app, file, notes) VALUES (new.rowid, new.app, new.file, new.notes); END});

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
is($receipts, 2, 'and the triggers filled the index as the rows were written');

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

	# --- an update is reflected by the update trigger -------------------------
	&subs::db_query('update appointments set file = ?, notes = ? where uuid = ?', '[]', 'paid the water bill', 'u1');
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

	# --- a delete is reflected by the delete trigger --------------------------
	&subs::db_query('delete from appointments where uuid = ?', 'u1');
	{
		my $r = Manager::help_search('water');
		is($r->{'count'}, 0, 'a deleted row stops matching');
		is_deeply($r->{'files'}, [], 'and names no file');
	}

	# --- a missing FTS table falls back to the LIKE scan ----------------------
	&subs::db_query('drop trigger appointments_fts_ai');
	&subs::db_query('drop trigger appointments_fts_ad');
	&subs::db_query('drop trigger appointments_fts_au');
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
	'the tool builds the table and triggers');
is(system($^X, $script, '--db', $plain_db, '--check', '--quiet'), 0,
	'--check then passes');
is(system($^X, $script, '--db', $plain_db, '--rebuild', '--quiet'), 0,
	'--rebuild forces a fresh index');
{
	my $dbh = DBI->connect("dbi:SQLite:dbname=$plain_db", '', '', { RaiseError => 1, PrintError => 0 });
	my $hit = $dbh->selectrow_array(q{select count(*) from appointments_fts where appointments_fts match '"tax"'});
	is($hit, 1, 'the rebuilt index answers the search');
	$dbh->disconnect;
}

done_testing();

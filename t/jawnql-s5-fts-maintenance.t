# tests-for: lib/JawnOS/Domain/Notes.pm lib/JawnOS/Domain/Migrations.pm scripts/find_fts_backfill.pl
# covers:    jawnql slice 5 trigger-free legacy FTS scaffold: the DAL-callable
#            external-content delete/reinsert helper, old-row selection and merged
#            update values, the opt-in trigger-drop migration/backfill switch, and
#            the domain map. Default triggers remain the live path; Key.pm/schema
#            wiring waits for coordinated shared claims. Fixtures only.

use strict;
use warnings;
no warnings 'once';
use utf8;

use FindBin;
use lib "$FindBin::Bin/lib", "t/lib", "$FindBin::Bin/../lib";
use Test::More;
use JawnOSTest;
use DBI;
use File::Temp qw(tempdir);
use File::Slurp qw(read_file);

my $root = root();

my $notes_src = read_file("$root/lib/JawnOS/Domain/Notes.pm");
like($notes_src, qr/sub legacy_fts_maintain/, 'Notes.pm exposes the DAL-callable maintenance entry');
like($notes_src, qr/sub legacy_fts_old_rows/, 'Notes.pm exposes old-row selection');
like($notes_src, qr/sub legacy_fts_delete_row/, 'Notes.pm exposes external-content FTS delete');

my $migrations = read_file("$root/lib/JawnOS/Domain/Migrations.pm");
like($migrations, qr/legacy_fts_trigger_free/, 'the trigger-drop migration is opt-in/gated');
like($migrations, qr/DROP TRIGGER IF EXISTS \$t/, 'gated trigger-drop SQL is present');
like($migrations, qr/appointments_fts_ai appointments_fts_ad appointments_fts_au/, 'appointments trigger drop list is present');
like($migrations, qr/notes_fts_ai notes_fts_ad notes_fts_au/, 'notes trigger drop list is present');

my $loader = read_file("$root/lib/JawnOS/Domain/Loader.pm");
like($loader, qr/legacy_fts_maintain/, 'new FTS helpers are in the domain loader map');

my $backfill = read_file("$root/scripts/find_fts_backfill.pl");
like($backfill, qr/trigger-free/, 'the backfill tool has a trigger-free opt-in mode');

# ---- notes helper against a trigger-free external-content FTS fixture --------
my $dir = tempdir(CLEANUP => 1);
mkdir "$dir/database" or die "mkdir fixture database: $!";
my $db_file = "$dir/database/jawnos.db";
my $dbh = DBI->connect("dbi:SQLite:dbname=$db_file", '', '', { RaiseError => 1, PrintError => 0 });

$dbh->do(q{
	create table notes (
		uuid varchar(255) unique, timestamp varchar(255), server_time varchar(255),
		app varchar(255), device varchar(255), text longtext, ost varchar(25),
		category varchar(255), status varchar(255) default 'open'
	)
});
$dbh->do(q{CREATE VIRTUAL TABLE notes_fts USING fts5(text, app, content='notes', content_rowid='rowid')});
# Deliberately no notes_fts_ai/ad/au triggers: this is the DAL-maintained path.

my @rows = (
	[ 'n1', 'notes', 'alpha launch notes' ],
	[ 'n2', 'work',  'beta budget review' ],
	[ 'n3', 'notes', 'gamma garden plan' ],
);
my $ins = $dbh->prepare('insert into notes (uuid, timestamp, server_time, app, text, ost) values (?,?,?,?,?,?)');
for my $r (@rows) {
	$ins->execute($r->[0], '1700000000000', '1700000000000', $r->[1], $r->[2], '');
}
$ins->finish;
$dbh->do(q{INSERT INTO notes_fts(notes_fts) VALUES('rebuild')});
$dbh->disconnect;

$gb::database_holder = {};
$subs::install_dir = $dir;

require JawnOS::Domain::Notes;
require JawnOS::Domain::Query;

sub fts_count {
	my ($term) = @_;
	my $q = subs::db_query('select count(*) as c from notes_fts where notes_fts match ?', '"' . $term . '"');
	my $h = $q ? $q->hashes->[0] : undef;
	return $h ? $h->{c} : undef;
}

is(subs::legacy_fts_available('notes'), 1, 'the trigger-free notes_fts fixture is detected');
is(fts_count('launch'), 1, 'rebuild populated the initial FTS index');

# Update: capture old rows before the content write, then the DAL helper does
# external-content delete(old) + insert(merged new).
my $old_n1 = subs::legacy_fts_old_rows('notes', { uuid => 'n1' });
is(scalar @$old_n1, 1, 'old-row selection finds n1 with rowid');
subs::db_query('update notes set text = ? where uuid = ?', 'alpha changed notes', 'n1');
ok(
	subs::legacy_fts_maintain('update', 'notes', {
		old_rows => $old_n1,
		data     => { text => 'alpha changed notes', app => 'notes' },
	}),
	'update maintenance deletes the old FTS row and inserts the merged one'
);
is(fts_count('launch'), 0, 'the old indexed text is removed');
is(fts_count('changed'), 1, 'the new indexed text is present');

# Delete: DAL selects old rows before deleting content, then passes them to the helper.
my $old_n2 = subs::legacy_fts_old_rows('notes', { uuid => 'n2' });
is(scalar @$old_n2, 1, 'old-row selection finds n2');
subs::db_query('delete from notes where uuid = ?', 'n2');
ok(subs::legacy_fts_maintain('delete', 'notes', { old_rows => $old_n2 }), 'delete maintenance removes the FTS row');
is(fts_count('budget'), 0, 'deleted content stops matching');

# Insert: after the content insert, the future DAL passes rowid + row.
subs::db_query(
	'insert into notes (uuid, timestamp, server_time, app, text, ost) values (?,?,?,?,?,?)',
	'n4', '1700000007000', '1700000007000', 'notes', 'delta fresh item', ''
);
my $n4 = subs::db_query('select rowid from notes where uuid = ?', 'n4')->hashes->[0];
ok(
	subs::legacy_fts_maintain('insert', 'notes', {
		rowid => $n4->{rowid},
		row   => { uuid => 'n4', text => 'delta fresh item', app => 'notes' },
	}),
	'insert maintenance indexes the new rowid'
);
is(fts_count('fresh'), 1, 'inserted content is searchable without a trigger');

# ---- backfill tool trigger-free mode builds FTS then drops triggers ----------
my $pdir = tempdir(CLEANUP => 1);
my $pdb = "$pdir/plain.db";
my $pdbh = DBI->connect("dbi:SQLite:dbname=$pdb", '', '', { RaiseError => 1, PrintError => 0 });
$pdbh->do(q{create table appointments (app text, uuid text, file text, notes text, timestamp text)});
$pdbh->do(
	'insert into appointments (app, uuid, file, notes, timestamp) values (?,?,?,?,?)',
	undef, 'notes', 'u1', '[{"name":"tax_receipt.pdf"}]', 'paid the tax bill', 1_800_000_000_000,
);
$pdbh->disconnect;

my $script = "$root/scripts/find_fts_backfill.pl";
is(system($^X, $script, '--db', $pdb, '--trigger-free', '--quiet'), 0,
	'find_fts_backfill --trigger-free builds and rebuilds without leaving triggers');

my $vbh = DBI->connect("dbi:SQLite:dbname=$pdb", '', '', { RaiseError => 1, PrintError => 0 });
my ($tax) = $vbh->selectrow_array(q{select count(*) from appointments_fts where appointments_fts match '"tax"'});
is($tax, 1, 'trigger-free backfill still populates appointments_fts');
my ($triggers) = $vbh->selectrow_array(
	q{select count(*) from sqlite_master where type = 'trigger' and name in ('appointments_fts_ai','appointments_fts_ad','appointments_fts_au')}
);
is($triggers, 0, 'trigger-free backfill drops the legacy appointments triggers');
$vbh->disconnect;

done_testing();

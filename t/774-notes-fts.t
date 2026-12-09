# tests-for: database/schema.sql lib/JawnOS/Domain/Migrations.pm lib/JawnOS/Domain/Notes.pm lib/JawnOS/Domain/Query.pm lib/JawnOS/Controller/manager_help.pm docs/AGENTS-facts.md
# covers:    the optional external-content FTS5 index over notes (text, app).
#            The schema and the boot migration declare the table and the three
#            one-line triggers; an insert, update and delete keep the index in
#            step; the MATCH path returns the same uuids as the LIKE scan for
#            sample terms and retries OR when AND answers nothing; a tombstoned
#            row stays out at the records call site and the LIKE fallback still
#            answers when notes_fts is dropped. Fixtures only - a throwaway
#            database, no real data.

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

# ---- the schema and the migration agree -----------------------------------
my $schema = read_file("$root/database/schema.sql");
like(
	$schema,
	qr/CREATE VIRTUAL TABLE IF NOT EXISTS notes_fts USING fts5\(text, app, content='notes', content_rowid='rowid'\)/,
	'schema.sql declares the external-content FTS5 index over text and app'
);
for my $suffix (qw(ai ad au)) {
	like(
		$schema,
		qr/^CREATE TRIGGER IF NOT EXISTS notes_fts_$suffix .*; END;$/m,
		"schema.sql trigger notes_fts_$suffix is on one line"
	);
}
like(
	$schema,
	qr/notes_fts_au AFTER UPDATE ON notes .*INSERT INTO notes_fts\(notes_fts, rowid, text, app\) VALUES \('delete', old\.rowid, old\.text, old\.app\); INSERT INTO notes_fts\(rowid, text, app\) VALUES \(new\.rowid, new\.text, new\.app\); END;/,
	'the update trigger deletes the old row and inserts the new one'
);

my $migrations = read_file("$root/lib/JawnOS/Domain/Migrations.pm");
like(
	$migrations,
	qr/CREATE VIRTUAL TABLE IF NOT EXISTS notes_fts USING fts5\(text, app, content='notes', content_rowid='rowid'\)/,
	'the boot migration creates the same table'
);
for my $suffix (qw(ai ad au)) {
	like(
		$migrations,
		qr/CREATE TRIGGER IF NOT EXISTS notes_fts_$suffix [^\n]*; END\}/,
		"the boot migration creates trigger notes_fts_$suffix on one line"
	);
}
like(
	$migrations,
	qr/insert into notes_fts\(notes_fts\) values\('rebuild'\)/,
	'and rebuilds existing rows'
);
like($migrations, qr/setting => 'notes_fts_ready'/, 'the first fill is guarded by its own marker');

my $loader = read_file("$root/lib/JawnOS/Domain/Loader.pm");
like($loader, qr/notes_fts_available notes_fts_search/, 'both helpers are in the domain map');

# ---- a throwaway database shaped like the real one ------------------------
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
$dbh->do(q{CREATE TRIGGER notes_fts_ai AFTER INSERT ON notes BEGIN INSERT INTO notes_fts(rowid, text, app) VALUES (new.rowid, new.text, new.app); END});
$dbh->do(q{CREATE TRIGGER notes_fts_ad AFTER DELETE ON notes BEGIN INSERT INTO notes_fts(notes_fts, rowid, text, app) VALUES ('delete', old.rowid, old.text, old.app); END});
$dbh->do(q{CREATE TRIGGER notes_fts_au AFTER UPDATE ON notes BEGIN INSERT INTO notes_fts(notes_fts, rowid, text, app) VALUES ('delete', old.rowid, old.text, old.app); INSERT INTO notes_fts(rowid, text, app) VALUES (new.rowid, new.text, new.app); END});

my @NOTE = (
	{ uuid => 'n1', app => 'notes', text => 'alpha launch notes',  ts => '1700000003000', ost => '' },
	{ uuid => 'n2', app => 'work',  text => 'beta budget review',  ts => '1700000002000', ost => '' },
	{ uuid => 'n3', app => 'notes', text => 'gamma garden plan',   ts => '1700000001000', ost => '' },
	{ uuid => 'n4', app => 'notes', text => 'alpha beta crossing', ts => '1700000004000', ost => '' },
	{ uuid => 'n5', app => 'notes', text => 'alpha gone secret',   ts => '1700000005000', ost => 'deleting' },
);
my $insert = $dbh->prepare('insert into notes (uuid, timestamp, server_time, app, text, ost) values (?,?,?,?,?,?)');
for my $r (@NOTE) {
	$insert->execute($r->{'uuid'}, $r->{'ts'}, $r->{'ts'}, $r->{'app'}, $r->{'text'}, $r->{'ost'});
}
$insert->finish;

sub indexed {
	my ($term) = @_;
	my $found = $dbh->selectcol_arrayref(
		'select rowid from notes_fts where notes_fts match ? order by rowid',
		undef, '"' . $term . '"'
	) || [];
	return $found;
}
sub uuids_for_rowids {
	my ($ids) = @_;
	return [ sort map { $dbh->selectrow_array('select uuid from notes where rowid = ?', undef, $_) } @{$ids} ];
}

# insert trigger
is_deeply(uuids_for_rowids(indexed('launch')), ['n1'], 'insert trigger indexes a new row');
is_deeply(uuids_for_rowids(indexed('work')), ['n2'], 'and indexes the app column too');

# delete trigger
$dbh->do(q{insert into notes (uuid, timestamp, server_time, app, text, ost) values ('n6','1700000006000','1700000006000','notes','ephemeral row','')});
is_deeply(uuids_for_rowids(indexed('ephemeral')), ['n6'], 'the inserted row is indexed');
$dbh->do(q{delete from notes where uuid = 'n6'});
is_deeply(indexed('ephemeral'), [], 'delete trigger removes the row from the index');

# update trigger
$dbh->do(q{update notes set text = 'delta changed' where uuid = 'n3'});
is_deeply(indexed('gamma'), [], 'update trigger removes the old text');
is_deeply(uuids_for_rowids(indexed('delta')), ['n3'], 'and indexes the new text');
$dbh->do(q{update notes set text = 'gamma garden plan' where uuid = 'n3'});
is_deeply(uuids_for_rowids(indexed('gamma')), ['n3'], 'restoring the text restores the index');

$dbh->disconnect;
ok(-s $db_file > 5000, 'the fixture database is a real file the app will open');

# ---- point the app's reader at the fixture --------------------------------
$gb::database_holder = {};
$subs::install_dir = $dir;

require JawnOS::Domain::Notes;
require JawnOS::Domain::Query;

no warnings 'redefine';
*subs::_voice_funnel_note_marker = sub { return 'deleting' };
*subs::_voice_funnel_note_text = sub { my ($t) = @_; return defined $t ? $t : '' };
*Manager::help_app_visible = sub { return 1 };

# ---- availability and the MATCH/LIKE agreement ----------------------------
is(subs::notes_fts_available(), 1, 'the index is detected');

my $like_uuids = sub {
	my ($term) = @_;
	my $q = subs::db_query('select uuid from notes where text like ? order by uuid', '%' . $term . '%');
	my $rows = $q ? $q->hashes : [];
	return [ sort map { $_->{'uuid'} } @{$rows} ];
};
my $fts_uuids = sub {
	my ($term) = @_;
	my $hits = subs::notes_fts_search($term);
	return [ sort @{ $hits || [] } ];
};

for my $term (qw(alpha beta gamma launch crossing)) {
	is_deeply($fts_uuids->($term), $like_uuids->($term), "MATCH and LIKE agree on '$term'");
}

is_deeply(
	[ sort @{ subs::notes_fts_search('alpha launch') || [] } ],
	['n1'],
	'AND keeps a phrase precise'
);
is_deeply(
	[ sort @{ subs::notes_fts_search('launch budget') || [] } ],
	['n1', 'n2'],
	'an empty AND answer is retried with OR'
);
is_deeply(subs::notes_fts_search('zz"top'), [], 'a term with a double quote is quoted, not FTS syntax');

# ---- the call site keeps its tombstone filter -----------------------------
my $reply = subs::_records_note({ text => 'alpha' }, undef, 'list', 'newest', 20, undef, undef);
my @texts = sort map { $_->{'text'} } @{ $reply->{'rows'} };
is_deeply(
	\@texts,
	[ 'alpha beta crossing', 'alpha launch notes' ],
	'the records reader returns the live matches and hides the tombstoned note'
);

# ---- dropping the index leaves the LIKE fallback --------------------------
subs::db_query('drop table notes_fts');
is(subs::notes_fts_available(), 0, 'a dropped index is not available');
ok(!defined subs::notes_fts_search('alpha'), 'search reports no index rather than no match');

my $fallback = subs::_records_note({ text => 'alpha' }, undef, 'list', 'newest', 20, undef, undef);
my @fallback_texts = sort map { $_->{'text'} } @{ $fallback->{'rows'} };
is_deeply(
	\@fallback_texts,
	[ 'alpha beta crossing', 'alpha launch notes' ],
	'the LIKE fallback still answers the same rows without the index'
);

done_testing();

# tests-for: lib/JawnOS/Domain/Key.pm lib/JawnOS/Domain/Notes.pm
# covers:    jawnql slice 5 default-off DAL hook for trigger-free legacy FTS.
#            The shared Key.pm seam captures old rows before update/delete and
#            calls the Notes helper only after successful writes; the live
#            trigger/default path stays unchanged until the coordinated
#            schema.sql/flag switch. Fixtures only.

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

my $key_src = read_file("$root/lib/JawnOS/Domain/Key.pm");
like($key_src, qr/JAWNOS_FTS_TRIGGER_FREE/, 'the DAL FTS hook is flag-gated/default-off');
like($key_src, qr/legacy_fts_old_rows/, 'Key.pm captures old FTS rows before update/delete');
like($key_src, qr/legacy_fts_maintain\('insert'/, 'insert DAL hook calls legacy_fts_maintain');
like($key_src, qr/legacy_fts_maintain\('update'/, 'update DAL hook calls legacy_fts_maintain');
like($key_src, qr/legacy_fts_maintain\('delete'/, 'delete DAL hook calls legacy_fts_maintain');

my $upd_pos = index($key_src, 'sub db_update');
my $upd_old = index($key_src, 'legacy_fts_old_rows', $upd_pos);
my $upd_write = index($key_src, '$db->update', $upd_pos);
ok($upd_pos > 0 && $upd_old > 0 && $upd_old < $upd_write, 'update captures old FTS rows before the content write');

my $del_pos = index($key_src, 'sub db_delete');
my $del_old = index($key_src, 'legacy_fts_old_rows', $del_pos);
my $del_write = index($key_src, '$db->delete', $del_pos);
ok($del_pos > 0 && $del_old > 0 && $del_old < $del_write, 'delete captures old FTS rows before the content write');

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
# Deliberately no notes_fts_ai/ad/au triggers: this fixture exercises the DAL hook.
$dbh->disconnect;

$gb::database_holder = {};
$subs::install_dir = $dir;
$ENV{JAWNOS_FTS_TRIGGER_FREE} = '1';

require JawnOS::Domain::Notes;
require JawnOS::Domain::Query;

sub fts_count {
	my ($term) = @_;
	my $q = subs::db_query('select count(*) as c from notes_fts where notes_fts match ?', '"' . $term . '"');
	my $h = $q ? $q->hashes->[0] : undef;
	return $h ? $h->{c} : undef;
}

my $ins = subs::db_insert('notes', {
	uuid => 'd1', app => 'notes', text => 'dal alpha launch',
	timestamp => '1700000000000', server_time => '1700000000000', ost => '1700000000000',
});
ok($ins, 'db_insert succeeds in the trigger-free fixture');
is(fts_count('alpha'), 1, 'insert hook indexes the new notes row without triggers');

my $upd = subs::db_update('notes',
	{ text => 'dal beta changed', server_time => '1700000001000' },
	{ uuid => 'd1' },
);
ok($upd, 'db_update succeeds in the trigger-free fixture');
is(fts_count('alpha'), 0, 'update hook removes the old FTS entry');
is(fts_count('beta'), 1, 'update hook inserts the merged FTS entry');

my $del = subs::db_delete('notes', { uuid => 'd1' });
ok($del, 'db_delete succeeds in the trigger-free fixture');
is(fts_count('beta'), 0, 'delete hook removes the FTS entry');
my $left = subs::db_query('select count(*) as c from notes where uuid = ?', 'd1')->hashes->[0]{c};
is($left, 0, 'the notes content row was deleted');

{
	local $ENV{JAWNOS_FTS_TRIGGER_FREE};
	my $off = subs::db_insert('notes', {
		uuid => 'd2', app => 'notes', text => 'dal off gamma',
		timestamp => '1700000002000', server_time => '1700000002000', ost => '1700000002000',
	});
	ok($off, 'default-off db_insert still succeeds');
	is(fts_count('gamma'), 0, 'default-off DAL does not maintain FTS; legacy triggers own the live default path');
}

done_testing();

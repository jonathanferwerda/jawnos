# tests-for: lib/JawnOS/Domain/Backup.pm
# covers:    A phone whose sqlite3 could not recreate the FTS virtual table still
#            listed it in `.tables`; the snapshot had no such table, so the
#            forbidden-table DROP killed the whole export. A missing table is
#            already absent from the snapshot and must not stop the rows that did
#            load from reaching a peer.

use strict;
use warnings;

use FindBin;
use lib "$FindBin::Bin/lib", "t/lib";
use Test::More;
use File::Slurp qw(read_file);
use RepoSource;
use feature 'signatures';
no warnings 'experimental::signatures';

my $root = repo_root();
my $backup = read_file("$root/lib/JawnOS/Domain/Backup.pm");

# --- every snapshot drop tolerates a table the schema dump did not make ----
my $unguarded = () = $backup =~ /^\s*\$tdb->query\('DROP TABLE '/mg;
is($unguarded, 0, 'no unguarded DROP TABLE is left in the snapshot builder');

my $d_guards = () = $backup =~ /eval \{ \$tdb->query\('DROP TABLE ' \. \$d\) \};/g;
is($d_guards, 2, 'both per-table drops are guarded');
like($backup, qr/eval \{ \$tdb->query\('DROP TABLE ' \. \$t\) \};/,
	'the forbidden-table drop is guarded');
like($backup, qr/select name from sqlite_master where type = 'trigger'/, 
	'the snapshot builder reads its triggers');
like($backup, qr/eval \{ \$tdb->query\('DROP TRIGGER ' \. \$tr->\{'name'\}\) \};/,
	'and drops each trigger so a missing FTS table cannot fire on insert');

# The exact forbidden-table loop, run against a snapshot that refuses the drop.
my ($loop) = $backup =~ /(\t\tforeach my \$t \( \@\{\$gb::forbidden->\{'tables'\}\} \).*?\n\t\t\})/s;
ok(defined $loop, 'the forbidden-table loop is readable');

{
	package gb;
	our %forbidden = ( tables => [ 'jawncode_index_fts' ] );
	package FakeSnapshot;
	sub query {
		my ($self, $sql) = @_;
		die "no such table: jawncode_index_fts\n" if $sql eq 'DROP TABLE jawncode_index_fts';
		return 1;
	}
	package ExportMissingTable;
	our @tables;
	our $tdb;
	package main;
}

my $code = "package ExportMissingTable;\nour \@tables = qw(jawncode_index_fts appointments);\nour \$tdb;\n"
	. "$loop\n1;";
my $ok = eval $code;
is($@, '', 'the extracted loop compiles');
ok($ok, 'the loop finishes when the forbidden table is already absent');

$ExportMissingTable::tdb = bless {}, 'FakeSnapshot';
@ExportMissingTable::tables = qw(jawncode_index_fts appointments);
$ok = eval $code;
is($@, '', 'a missing forbidden table does not kill the export loop');
is_deeply(\@ExportMissingTable::tables, [ 'appointments' ],
	'the forbidden table is still left out and the real table is carried on');

done_testing();

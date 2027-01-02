# tests-for: database/schema.sql
# covers:    database/schema.sql is the tracked shape of the house database.

use strict;
use warnings;

use FindBin;
use lib "$FindBin::Bin/lib", "t/lib";
use Test::More;
use JawnOSTest;
use DBI;

# database/schema.sql is the tracked shape of the house database. Loading it into
# an in-memory SQLite proves every statement is valid and that the sync columns
# are where the rail expects them.

my $root = JawnOSTest::root();
my $sql = do {
	local $/;
	open(my $fh, '<', "$root/database/schema.sql") or die "schema.sql: $!";
	<$fh>;
};
ok(defined $sql && length $sql, 'schema.sql is readable');

# The file separates statements with ";\n". The FTS triggers keep every inner
# semicolon on the same line and end with "END;\n", so a split is still exact
# (the app's own bootstrap reads the whole file the same way).
my @statements = grep { /\S/ } split /;[ \t]*\n/, $sql;
cmp_ok(scalar(@statements), '>', 50, 'the schema is a set of statements');

my $dbh = DBI->connect('dbi:SQLite:dbname=:memory:', '', '',
	{ RaiseError => 1, PrintError => 0 });
ok($dbh, 'an in-memory SQLite database opens');

my @failed;
for my $i (0 .. $#statements) {
	my $ok = eval { $dbh->do($statements[$i]); 1 };
	push @failed, 'statement ' . ($i + 1) . ': ' . ($@ || 'failed')
		unless $ok;
}
is_deeply(\@failed, [], 'every schema statement executes')
	or diag(join("\n", @failed));

my $tables = $dbh->selectall_arrayref(
	"SELECT name FROM sqlite_master WHERE type='table' AND name NOT LIKE 'sqlite_%' ORDER BY name"
);
my %has = map { $_->[0] => 1 } @$tables;

# The tables the app's core data model names (AGENTS.md "Data model").
for my $table (qw(
	appointments mailbox notes warehouse model option subcategory continent
	magazine credentials devices staged_appointments
)) {
	ok($has{$table}, "schema has table $table");
}

# AGENTS.md: every synced table carries ost and server_time, or the rail skips
# it. The two pieces of local sync bookkeeping are the old exception;
# appointments_daily and appointments_timeofday are derived from appointments and
# are deliberately not synced, so they also have neither column (a table with
# server_time would join the rail). backfills (Run.pm run_backfills) records each
# one-time backfill by name and carries server_time only.
my @missing;
for my $row (@$tables) {
	my $table = $row->[0];
	# The FTS virtual table and its shadow tables are an index, not house data:
	# they carry no ost/server_time by design and are never synced.
	next if $table =~ /_fts(?:_|$)/;
	my $columns = $dbh->selectall_arrayref(qq{PRAGMA table_info("$table")});
	my %column = map { $_->[1] => 1 } @$columns;
	push @missing, $table unless $column{ost} && $column{server_time};
}
is_deeply(\@missing, [ 'appointments_daily', 'appointments_timeofday', 'backfills', 'sync_cursors', 'sync_jobs' ],
	'only the sync bookkeeping and the derived rollups lack ost/server_time')
	or diag('tables without both columns: ' . join(', ', @missing));

my $indexes = $dbh->selectall_arrayref(
	"SELECT name FROM sqlite_master WHERE type='index' AND name NOT LIKE 'sqlite_%'"
);
cmp_ok(scalar(@$indexes), '>', 0, 'the schema creates indexes');

# The appointment JSON columns are declared DOCUMENT (jawnql decision 22):
# SQLite stores JSON text in them, while the jawnql schema/import treats them
# as canonical JDoc values.
my %appt_type = map { $_->[1] => $_->[2] }
	@{ $dbh->selectall_arrayref('PRAGMA table_info(appointments)') || [] };
for my $col (qw(data formulas measures options duties taxes)) {
	is($appt_type{$col}, 'DOCUMENT', "appointments.$col is a DOCUMENT column");
}

done_testing();

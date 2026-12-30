#!/usr/bin/env perl
# find_fts_backfill.pl - build or check the Guide find's appointments_fts index.
#
#   perl scripts/find_fts_backfill.pl [--db PATH] [--check] [--rebuild]
#
# The Guide's find searches appointments by app, file and notes. The FTS5
# external-content table and its triggers are created by the migration (and
# database/schema.sql for a fresh house); this is the manual lever for a
# database that predates them, or for checking that the index is not empty.
#
#   (no flags)   create the table and triggers if missing, then fill the index
#                when it is empty and appointments has rows
#   --check      write nothing; exit 1 when the table or a trigger is missing,
#                or the index is empty while appointments has text to index
#   --rebuild    force a full rebuild even when the index already has rows
#   --db PATH    the database to open (default: the tree's own database)
#
# The rebuild is one SQLite statement over the whole log, so it takes a write
# lock for its duration; run it while the house is quiet. Idempotent: a second
# run with a populated index and no --rebuild changes nothing.
use strict;
use warnings;
use FindBin;
use DBI;
use Getopt::Long;

my $store = (defined $ENV{'JAWNOS_STORE_DIR'} && length $ENV{'JAWNOS_STORE_DIR'})
	? $ENV{'JAWNOS_STORE_DIR'}
	: "$FindBin::Bin/..";
my $db_path = "$store/database/jawnos.db";
my ($check, $rebuild, $quiet, $help) = (0, 0, 0, 0);
my $trigger_free = 1;   # trigger-free is the shipped default; --with-triggers rolls back
GetOptions(
	'db=s'    => \$db_path,
	'check'   => \$check,
	'rebuild' => \$rebuild,
	'trigger-free' => sub { $trigger_free = 1 },
	'with-triggers' => sub { $trigger_free = 0 },
	'quiet'   => \$quiet,
	'help|h'  => \$help,
) or exit 2;

if ($help) {
	print <<'USAGE';
find_fts_backfill.pl - build or check the Guide find's appointments_fts index

  perl scripts/find_fts_backfill.pl [--db PATH] [--check] [--rebuild] [--quiet]

  (no flags)  create the index if missing, drop any legacy FTS triggers, and
              fill an empty index (trigger-free is the default)
  --check     write nothing; exit 1 if the index is missing, legacy triggers
              remain, or the index is empty while appointments has text
  --rebuild   force a full rebuild even when the index already has rows
  --trigger-free  explicit form of the default (accepted for old callers)
  --with-triggers roll back to the legacy SQL triggers (no DAL default)
  --db PATH   the database to open (default: this tree's own database)
USAGE
	exit 0;
}

my @DDL = (
	"CREATE VIRTUAL TABLE IF NOT EXISTS appointments_fts USING fts5(app, file, notes, content='appointments', content_rowid='rowid')",
	"CREATE TRIGGER IF NOT EXISTS appointments_fts_ai AFTER INSERT ON appointments BEGIN INSERT INTO appointments_fts(rowid, app, file, notes) VALUES (new.rowid, new.app, new.file, new.notes); END",
	"CREATE TRIGGER IF NOT EXISTS appointments_fts_ad AFTER DELETE ON appointments BEGIN INSERT INTO appointments_fts(appointments_fts, rowid, app, file, notes) VALUES ('delete', old.rowid, old.app, old.file, old.notes); END",
	"CREATE TRIGGER IF NOT EXISTS appointments_fts_au AFTER UPDATE ON appointments BEGIN INSERT INTO appointments_fts(appointments_fts, rowid, app, file, notes) VALUES ('delete', old.rowid, old.app, old.file, old.notes); INSERT INTO appointments_fts(rowid, app, file, notes) VALUES (new.rowid, new.app, new.file, new.notes); END",
);
my @TRIGGER = qw(appointments_fts_ai appointments_fts_ad appointments_fts_au);

die "find_fts_backfill: no database at $db_path\n" unless -e $db_path;

my $dbh = DBI->connect("dbi:SQLite:dbname=$db_path", '', '', {
	RaiseError => 1,
	PrintError => 0,
	AutoCommit => 1,
});
$dbh->do('PRAGMA busy_timeout = 15000');

my $has_appointments = $dbh->selectrow_array(
	"select 1 from sqlite_master where type = 'table' and name = 'appointments'"
);
unless ($has_appointments) {
	print STDERR "find_fts_backfill: $db_path has no appointments table\n";
	exit 2;
}

my $has_table = sub {
	return $dbh->selectrow_array(
		"select 1 from sqlite_master where type = 'table' and name = 'appointments_fts'"
	) ? 1 : 0;
};

my $present_triggers = sub {
	my $have = $dbh->selectcol_arrayref(
		"select name from sqlite_master where type = 'trigger' and name in (?,?,?)",
		undef, @TRIGGER,
	) || [];
	return sort @{$have};
};

# Rows that have a word for the index to hold. A row whose searched columns are
# only an empty attachment list contributes nothing, so it cannot be counted as
# missing.
my $content_rows = sub {
	my ($n) = $dbh->selectrow_array(
		"select count(*) from appointments"
		. " where coalesce(app,'') <> '' or coalesce(notes,'') <> ''"
		. " or coalesce(file,'') not in ('', '[]', '[ ]')"
	);
	return $n || 0;
};

# Whether the FTS index itself holds anything. count(*) on an external-content
# table answers from the content table, so it cannot tell a built index from an
# empty one; fts5vocab reads the index's own vocabulary. One row is enough, so
# this stays cheap on a 100k-row log.
my $index_built = sub {
	return 0 unless $has_table->();
	$dbh->do('DROP TABLE IF EXISTS temp.find_fts_vocab');
	$dbh->do(q{CREATE VIRTUAL TABLE temp.find_fts_vocab USING fts5vocab(main, appointments_fts, "row")});
	my ($found) = $dbh->selectrow_array('SELECT 1 FROM temp.find_fts_vocab LIMIT 1');
	$dbh->do('DROP TABLE temp.find_fts_vocab');
	return $found ? 1 : 0;
};

if ($check) {
	my @problem;
	unless ($has_table->()) {
		push @problem, 'the appointments_fts table is missing';
	}
	else {
		my @present = $present_triggers->();
		if ($trigger_free) {
			push @problem, 'legacy trigger(s) still present: ' . join(', ', @present) if @present;
		}
		else {
			my %have = map { $_ => 1 } @present;
			my @missing = grep { !$have{$_} } @TRIGGER;
			push @problem, 'missing trigger(s): ' . join(', ', @missing) if @missing;
		}
		my $content = $content_rows->();
		push @problem, "the index is empty while appointments has $content row(s) with text"
			if $content && !$index_built->();
		print "find_fts_backfill: ok - the index has entries\n" unless @problem || $quiet;
	}
	print STDERR "find_fts_backfill: $_\n" for @problem;
	exit(@problem ? 1 : 0);
}

$dbh->do($DDL[0]);
if ($trigger_free) {
	$dbh->do(qq{DROP TRIGGER IF EXISTS $_}) for @TRIGGER;
}
else {
	$dbh->do($DDL[$_]) for 1 .. $#DDL;
}

my $content = $content_rows->();
my $built = $index_built->();
my $did_rebuild = 0;
if ($rebuild || ($content && !$built)) {
	$dbh->do(q{INSERT INTO appointments_fts(appointments_fts) VALUES('rebuild')});
	$did_rebuild = 1;
	$built = $index_built->();
}

unless ($quiet) {
	my $verb = $did_rebuild ? 'rebuilt' : 'already built';
	my $state = $built ? 'the index has entries' : 'the index is empty';
	my $mode = $trigger_free ? 'trigger-free' : 'legacy triggers';
	print "find_fts_backfill: $verb - $state, $content row(s) with text in appointments ($mode)\n";
}
exit 0;

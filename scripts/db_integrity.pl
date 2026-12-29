#!/usr/bin/perl
# db_integrity.pl - a timed, read-only SQLite quick_check.
#
#   perl scripts/db_integrity.pl [--db PATH] [--report PATH] [--json] [--help]
#
# quick_check finds the damage an interrupted write leaves - a page the b-tree
# cannot initialise, an index that no longer matches its table - without the
# write lock a VACUUM needs, so it is safe while the house is up. The
# jawnos-db-integrity timer runs it every six hours beside the daily
# stopped-tree maintenance pass.
#
# The check uses DBD::SQLite, the engine the app itself uses: the system sqlite3
# may be built without FTS5, and the two engines can disagree about an
# expression index whose key carries a decimal (a note, not damage).
#
# Exit 0 when the database answers ok, 1 when it reports damage, 2 when it
# cannot be opened. The verdict is written to a small report under the state
# directory, so the Sys panel and the Guide can read it; a failure also makes
# the timer's unit exit 1, which `systemctl --failed` and the journal name.
use strict;
use warnings;
use utf8;

use FindBin;
use lib "$FindBin::Bin/../lib";
use Getopt::Long qw(GetOptionsFromArray);
use JSON::PP ();
use File::Path qw(make_path);
use File::Basename qw(dirname);
require DBI;

# CLI text is arbitrary Unicode (database paths and quick_check lines); the
# encoding layer encodes character strings on the way out instead of warning
# Wide character in print.
binmode(STDOUT, ':encoding(UTF-8)');
binmode(STDERR, ':encoding(UTF-8)');

chdir "$FindBin::Bin/.." or die "db_integrity: cannot enter the tree: $!\n";

my %opt = (json => 0);
unless (GetOptionsFromArray(\@ARGV, \%opt, 'db=s', 'report=s', 'json', 'help')) {
	print STDERR "db_integrity: bad arguments\n";
	exit 2;
}
if ($opt{'help'}) {
	print <<'TEXT';
db_integrity.pl - a timed, read-only SQLite quick_check

  perl scripts/db_integrity.pl [--db PATH] [--report PATH] [--json]

  --db PATH      check this database (default database/jawnos.db)
  --report PATH  write the verdict here (default the state directory's
                 db_integrity.json)
  --json         print the report as one JSON object
  --help         this text

Exit 0 on ok, 1 on damage, 2 when the database cannot be opened. The check is
read-only and takes no write lock, so it is safe while the house is up.
TEXT
	exit 0;
}

# A bare --db is a scratch or test copy. The default is the live house.
my $db = defined $opt{'db'} ? $opt{'db'} : 'database/jawnos.db';
my $report = $opt{'report'};
unless (defined $report && length $report) {
	my $state = eval {
		require JawnOS::Platform::Paths;
		JawnOS::Platform::Paths::state_dir();
	} || '';
	unless (length $state) {
		$state = (($ENV{'XDG_STATE_HOME'} || (($ENV{'HOME'} || '.') . '/.local/state')) . '/jawnos');
	}
	$report = $state . '/db_integrity.json';
}

sub write_report {
	my ($data) = @_;
	my $dir = dirname($report);
	eval { make_path($dir) } unless -d $dir;
	my $tmp = "$report.$$.tmp";
	# The report is a character string (JSON::PP->new->canonical without ->utf8),
	# so the file itself carries the UTF-8 layer.
	return 0 unless open(my $fh, '>:encoding(UTF-8)', $tmp);
	print {$fh} JSON::PP->new->canonical->encode($data);
	close $fh;
	rename $tmp, $report or do { unlink $tmp; return 0 };
	return 1;
}

sub emit {
	my ($data) = @_;
	&write_report($data);
	if ($opt{'json'}) {
		print JSON::PP->new->canonical->encode($data), "\n";
		return;
	}
	print 'database: ' . $data->{'database'} . "\n";
	if ($data->{'error'}) {
		print 'quick_check: could not read the database: ' . $data->{'error'} . "\n";
		return;
	}
	if ($data->{'ok'}) {
		print "quick_check: ok\n";
		return;
	}
	print "quick_check: DAMAGE\n";
	print "  $_\n" for @{ $data->{'lines'} || [] };
	return;
}

unless (defined $db && length $db && -e $db) {
	&emit({ checked_at => int(time() * 1000), database => $db, ok => 0,
		lines => [], error => 'no database at this path' });
	exit 2;
}

my $dbh = DBI->connect("dbi:SQLite:dbname=$db", '', '', {
	RaiseError => 0, PrintError => 0, AutoCommit => 1,
	sqlite_use_immediate_transaction => 0,
});
unless ($dbh) {
	&emit({ checked_at => int(time() * 1000), database => $db, ok => 0,
		lines => [], error => 'the database could not be opened' });
	exit 2;
}
eval { $dbh->do('PRAGMA busy_timeout = 8000') };

my @lines;
my $error;
{
	local $@;
	my $rows = eval { $dbh->selectall_arrayref('PRAGMA quick_check') };
	if ($@) { $error = $@; }
	elsif (ref $rows eq 'ARRAY') {
		@lines = map { defined $_->[0] ? $_->[0] : '' } @{$rows};
	}
}
$error =~ s/\s+/ /g if defined $error;
@lines = ('quick_check did not answer: ' . $error) if defined $error && length $error && !@lines;
eval { $dbh->disconnect };

my $ok = (@lines == 1 && lc($lines[0] // '') eq 'ok') ? 1 : 0;
my $data = {
	checked_at => int(time() * 1000),
	database => $db,
	ok => $ok,
	lines => \@lines,
	defined $error ? (error => $error) : (),
};
&emit($data);
exit($ok ? 0 : 1);

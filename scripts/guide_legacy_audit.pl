#!/usr/bin/env perl
# guide_legacy_audit.pl - the retired Guide verbs and their compatibility count.
#
#   perl scripts/guide_legacy_audit.pl [--db PATH] [--device CLASS] [--json] [--help]
#
# The typed Guide's contract is the new front door, but the executor still runs
# every legacy action and the machine keeps a small counter of the old top-level
# shapes it still sees (Domain::GuideLegacy). This script prints:
#
#   a. the curated retired verbs and the contract verb each maps to;
#   b. this machine's `__president/guide_legacy_counts` counter, keyed by the
#      legacy action name.
#
# Strictly read-only: the database is opened with PRAGMA query_only = 1 and the
# script never writes a row, a setting or a file, and reads no live semantic or
# memory index. The counter is written by the controller's `warn` mode, so this
# report is the place to see which legacy verbs are still in use before a
# branch is removed.
#
# Exit 0 when the audit ran (findings are not failures), 2 on usage/setup errors.
use strict;
use warnings;
use utf8;

use FindBin qw($Bin);
use lib "$Bin/../lib";

use File::Spec ();
use Getopt::Long qw(GetOptions);
use JSON::PP ();
use JawnOS::DB;

my $ROOT = File::Spec->rel2abs("$Bin/..");

sub usage {
	my ($code) = @_;
	my $out = $code ? \*STDERR : \*STDOUT;
	print $out <<'TXT';
usage: perl scripts/guide_legacy_audit.pl [--db PATH] [--device CLASS] [--json] [--help]

  --db PATH        the house database (default ./database/jawnos.db)
  --device CLASS   read that device row instead of this machine's own
  --json           print one JSON object
  --help           this text
TXT
	exit $code;
}

my %opt;
GetOptions(\%opt, 'db=s', 'device=s', 'json', 'help|h') or usage(2);
usage(0) if $opt{'help'};

my $DB_PATH = defined $opt{'db'} && length $opt{'db'}
	? $opt{'db'} : './database/jawnos.db';
$DB_PATH = File::Spec->rel2abs($DB_PATH)
	unless File::Spec->file_name_is_absolute($DB_PATH);
unless (-e $DB_PATH) {
	print STDERR "guide legacy audit: no database at $DB_PATH - run this from the house's own tree\n";
	exit 2;
}

# ---- the code under test ----------------------------------------------------
# The real modules by name, plus the loader so the count read is the same path
# the app takes. No subroutines.pl: it wants a config.json.
eval {
	require JawnOS::Domain::Loader;
	require JawnOS::Domain::GuideLegacy;
	# Load the modules that define the grabber and the device detector before the
	# read-only override below, so a late AUTOLOAD cannot replace it.
	require JawnOS::Domain::Key;
	require JawnOS::Domain::Name;
	require JawnOS::Domain::Say;
	1;
} or do {
	my $error = $@ || 'unknown load error';
	print STDERR "guide legacy audit: could not load the app modules: $error\n";
	exit 2;
};

# ---- the database, read-only ------------------------------------------------
my $ADAPTER = JawnOS::DB->new(dbfile => $DB_PATH);
my $SQL = $ADAPTER->sqlite;
my $DB = $ADAPTER;
unless (eval { $DB->query('PRAGMA query_only = 1'); 1 }) {
	print STDERR "guide legacy audit: could not open $DB_PATH read-only\n";
	exit 2;
}
{
	no warnings 'once';
	no warnings 'redefine';
	*subs::database_grabber = sub { return ($DB, $DB_PATH, $SQL) };
	# The counter rides this machine's own device row. --device is for looking at
	# another row; otherwise let the real detector name this machine.
	if (defined $opt{'device'} && length $opt{'device'}) {
		my $device = $opt{'device'};
		*subs::device_setter = sub { return $device };
	}
}

my $device = eval { subs::device_setter() };
$device = '' unless defined $device && !ref $device;
my $verbs = eval { subs::guide_legacy_verbs() } || [];
my $counts = eval { subs::guide_legacy_counts() } || {};
my $total = 0;
$total += $_ for values %{$counts};

if ($opt{'json'}) {
	my %map = map { $_ => $subs::GUIDE_LEGACY_MAP{$_} } @{$verbs};
	print JSON::PP->new->canonical->pretty->encode({
		ok => 1,
		device => $device,
		retired => $verbs,
		map => \%map,
		counts => $counts,
		total => $total,
	});
	exit 0;
}

print "Guide legacy retirement (read-only)\n";
print 'Machine device: ' . (length($device) ? $device : 'unknown') . "\n";
print 'Retired verbs: ' . scalar(@{$verbs}) . "\n";
printf "  %-12s %-8s %s\n", 'legacy', 'verb', 'count';
foreach my $name ( @{$verbs} ) {
	printf "  %-12s %-8s %d\n", $name, ($subs::GUIDE_LEGACY_MAP{$name} // ''), ($counts->{$name} // 0);
}
print 'Total counted: ' . $total . "\n";
print "Counts: __president/guide_legacy_counts\n";
exit 0;

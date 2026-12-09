#!/usr/bin/env perl
# jawncode_index_status.pl - report (or rebuild) this machine's jawncode index.
#
#   perl scripts/jawncode_index_status.pl [--json] [--refresh]
#
# The durable source of truth for an active definition is the synced agent_tools
# table; jawncode_index is this machine's compact copy of those merged rows and
# jawncode_index_meta records how far it has been built. This prints the counts
# the panel shows and, with --refresh, runs one incremental reconcile first.
# Read-only except for --refresh, which touches only the two local tables.
use strict;
use warnings;
use FindBin;
chdir "$FindBin::Bin/.." or die "jawncode_index_status: cannot find the jawnos root: $!\n";
require './perl/subroutines.pl';

my ($json, $refresh) = (0, 0);
foreach my $arg (@ARGV) {
	if ($arg eq '--json') { $json = 1 }
	elsif ($arg eq '--refresh') { $refresh = 1 }
	elsif ($arg eq '--help' || $arg eq '-h') {
		print "usage: perl scripts/jawncode_index_status.pl [--json] [--refresh]\n";
		exit 0;
	}
}

my $status = subs::jawncode_index_status({ refresh => $refresh ? 1 : 0 });

if ($json) {
	require Mojo::JSON;
	print Mojo::JSON::encode_json($status), "\n";
	exit($status->{'stale'} ? 1 : 0);
}

printf "jawncode index: schema %s, %d active definition(s), %d indexed\n",
	$status->{'schema_version'}, $status->{'table_rows'}, $status->{'indexed_rows'};
printf "  manifest rows %d, watermark %s, built %s (%sms)\n",
	$status->{'manifest_rows'}, ($status->{'watermark'} || '-'),
	($status->{'built_at'} || '-'), ($status->{'build_ms'} || 0);
printf "  FTS mirror %s (%d row(s)%s)\n",
	$status->{'fts_present'} ? 'present' : 'absent',
	($status->{'fts_rows'} || 0),
	$status->{'fts_present'} ? ($status->{'fts_in_sync'} ? ', in sync' : ', OUT OF SYNC') : '';
printf "  status: %s\n", $status->{'stale'} ? 'STALE - run with --refresh' : 'current';
exit($status->{'stale'} ? 1 : 0);

#!/usr/bin/perl
# office_asset_gc.pl - collect embedded Office pictures that nothing references.
#
#   perl scripts/office_asset_gc.pl                         # dry run
#   perl scripts/office_asset_gc.pl --apply                 # remove files + rows
#   perl scripts/office_asset_gc.pl --apply --min-age-hours 1 --json
#
# An office_asset row is live while the document's current model or any revision
# model names its id. An id no model names is garbage, and its house file goes
# too. A recent unreferenced row is kept (default 24 hours): an upload lands the
# row before the first save, so the document may still be in the browser. Files
# outside document_location/Office/assets are never unlinked, and a file that
# cannot be removed keeps its row so a later run retries it.
#
# Dry by default: nothing is written without --apply. The rule and the walk:
# lib/JawnOS/Office/Store.pm (office_asset_gc), docs/office-roadmap.md §4.5.
use strict;
use warnings;
use FindBin;

my ($apply, $json, $min_age_hours) = (0, 0, 24);
for (my $i = 0; $i < @ARGV; $i++) {
	my $arg = $ARGV[$i];
	if ($arg eq '--apply') { $apply = 1 }
	elsif ($arg eq '--json') { $json = 1 }
	elsif ($arg eq '--min-age-hours') {
		$min_age_hours = $ARGV[$i + 1] if defined $ARGV[$i + 1] && $ARGV[$i + 1] =~ /^\d+(?:\.\d+)?$/;
		$i++;
	}
	elsif ($arg eq '--help' || $arg eq '-h') {
		print "usage: $0 [--apply] [--min-age-hours H] [--json]\n";
		exit 0;
	}
	else {
		die "unknown argument: $arg\n";
	}
}

require Mojo::JSON;
chdir "$FindBin::Bin/.." or die "cannot find the jawnos root: $!";
use lib "$FindBin::Bin/../lib";
require './perl/subroutines.pl';
require JawnOS::Office::Store;

my $res = JawnOS::Office::Store::office_asset_gc({
	apply         => $apply,
	min_age_hours => $min_age_hours,
});

if ($json) {
	print Mojo::JSON::encode_json($res), "\n";
	exit 0;
}

printf "office asset GC - %s, min age %s hour(s)\n",
	$apply ? 'APPLIED' : 'dry run (pass --apply to remove)',
	(($res->{'min_age_ms'} || 0) / 3600000);
printf "  rows scanned:   %d\n", $res->{'scanned'};
printf "  referenced:     %d row(s), %d id(s) named by a model\n", $res->{'kept_referenced'}, $res->{'referenced'};
printf "  too young:      %d\n", $res->{'kept_young'};
printf "  %s:      %d\n", $apply ? 'collected' : 'would collect', $res->{'collected'};
printf "  files removed:  %d\n", $res->{'files_deleted'};
printf "  rows removed:   %d\n", $res->{'rows_deleted'};
printf "  empty folders:  %d\n", $res->{'dirs_removed'};
foreach my $item ( @{ $res->{'items'} || [] } ) {
	printf "  - %s  %s  %s\n", $item->{'uuid'}, ($item->{'mime'} || '-'), ($item->{'file'} || '(no file)');
}
foreach my $skip ( @{ $res->{'skipped'} || [] } ) {
	printf "  kept %s: %s%s\n", $skip->{'uuid'}, $skip->{'reason'},
		(defined $skip->{'file'} ? " ($skip->{'file'})" : '');
}
foreach my $err ( @{ $res->{'errors'} || [] } ) {
	printf "  ERROR %s: %s\n", $err->{'uuid'}, $err->{'error'};
}
exit 0;

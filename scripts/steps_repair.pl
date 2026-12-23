#!/usr/bin/env perl

# steps_repair.pl - rebuild the phone step spans an hourly haircut inflated.
#
#   perl scripts/steps_repair.pl              # dry run: count what would change
#   perl scripts/steps_repair.pl --apply      # write
#   perl scripts/steps_repair.pl --since <ms> # only rewrite buckets at or after this moment
#
# Before the step source state kept its warranty, alarm_haircut deleted the
# phone's counter state every hour. The next sample then counted the whole
# cumulative counter as one 60-second span. This rebuilds those spans from the
# counter sequence, removes hourly rows left empty, and marks rewritten rows so
# a peer's old copy cannot union the artifacts back on the next sync. Run it on
# one machine; the marked rows carry the repair across the house.
#
# Run it from this tree. To write into the live house's database while running a
# worktree's copy of the code, point the store at the house:
#
#   JAWNOS_STORE_DIR=/home/jawn/jawnos perl scripts/steps_repair.pl --apply
use strict;
use warnings;
use FindBin;
chdir "$FindBin::Bin/.." or die "cannot find the jawnos root: $!";
require './perl/subroutines.pl';

my $apply = 0;
my $json = 0;
my $since;
for (my $i = 0; $i < @ARGV; $i++) {
	if ($ARGV[$i] eq '--apply') { $apply = 1; }
	elsif ($ARGV[$i] eq '--json') { $json = 1; }
	elsif ($ARGV[$i] eq '--since' && defined $ARGV[$i + 1] && $ARGV[$i + 1] =~ /^\d+$/) {
		$since = $ARGV[$i + 1] + 0;
		$i++;
	}
	elsif ($ARGV[$i] eq '--help') {
		print "usage: perl scripts/steps_repair.pl [--since <epoch-ms>] [--apply] [--json]\n";
		exit 0;
	}
}

my $opts = { apply => $apply, since => $since };
my $res = &subs::steps_repair_apply($opts);
my $s = $res->{'summary'} || {};

if ($json) {
	require Mojo::JSON;
	print Mojo::JSON::encode_json($res), "\n";
	exit 0;
}

printf "%d step row(s) scanned, %d artifact span(s) rebuilt.\n",
	$s->{'rows_scanned'} || 0, $s->{'artifacts'} || 0;
printf "phone steps recorded %d, rebuilt %d.\n",
	$s->{'phone_before'} || 0, $s->{'phone_after'} || 0;
printf "%d update(s), %d insert(s), %d delete(s)%s.\n",
	$s->{'updates'} || 0, $s->{'inserts'} || 0, $s->{'deletes'} || 0,
	$apply ? " applied" : ' - dry run, pass --apply to write';

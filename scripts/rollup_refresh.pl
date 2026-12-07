#!/usr/bin/perl
# rollup_refresh.pl - refresh the daily appointment rollup.
#
#   perl scripts/rollup_refresh.pl [--full] [--days N] [--check] [--json]
#
# `appointments_daily` is the per-house-day/-app/-type aggregate over
# `appointments` (lib/JawnOS/Domain/Rollup.pm). The jawncode tick keeps the last
# two days current; this is the one-shot entry for a backfill, a wider window or
# an ops check. It is not a daemon and starts nothing in the background.
#
#   --full      rebuild every day from the appointment log
#   --days N    re-aggregate the last N house-zone days (default 2)
#   --check     report whether the rollup is missing, ready or stale
#   --json      print the result as JSON
#
# Exit: 0 ok (a check that is ready and not stale), 1 a failure or a stale/missing
# rollup on --check, 2 usage. --check is the cron-friendly form: a non-zero exit
# is the signal to run --full or --days.
use strict;
use warnings;
use utf8;

use FindBin qw($RealBin);
use Getopt::Long qw(GetOptions);
use JSON::PP ();

my %opt;
GetOptions(\%opt, 'full', 'days=i', 'check', 'json', 'help|h') or usage(2);
usage(0) if $opt{'help'};
if (defined $opt{'days'} && $opt{'days'} < 1) {
	print STDERR "rollup_refresh: --days wants a positive number of days\n";
	exit 2;
}
if ($opt{'check'} && $opt{'full'}) {
	print STDERR "rollup_refresh: --check and --full ask for different things\n";
	exit 2;
}

chdir "$RealBin/.." or die "rollup_refresh: cannot find the jawnos root: $!\n";
# A bare script returns the app instead of starting a server.
$ENV{'PURPOSE'} = '';
eval { require './perl/Manager.pl'; 1 }
	or die "rollup_refresh: no house here (config.json?): $@\n";

my $result;
if ($opt{'check'}) {
	$result = eval { subs::rollup_check() };
}
else {
	my %args = (full => ($opt{'full'} ? 1 : 0));
	$args{'days'} = $opt{'days'} if defined $opt{'days'};
	$result = eval { subs::rollup_refresh(%args) };
}
unless (ref $result eq 'HASH') {
	print STDERR 'rollup_refresh: the rollup could not run: ' . ($@ || 'unknown error') . "\n";
	exit 1;
}

my $exit;
if ($opt{'check'}) {
	$exit = ($result->{'ok'} && !$result->{'stale'}) ? 0 : 1;
}
else {
	$exit = $result->{'ok'} ? 0 : 1;
}

if ($opt{'json'}) {
	print JSON::PP->new->canonical->pretty->encode($result);
	print "\n";
	exit $exit;
}

if ($opt{'check'}) {
	my $state = !$result->{'table'} ? 'missing'
		: $result->{'stale'} ? 'stale'
		: 'ready';
	printf "appointments_daily: %s\n", $state;
	printf "  rows: %d across %d day(s)\n", ($result->{'rows'} // 0), ($result->{'days'} // 0);
	printf "appointments_timeofday: %s, %d row(s)\n",
		($result->{'tod_table'} ? 'present' : 'missing'), ($result->{'tod_rows'} // 0);
	printf "  marker: %s\n", $result->{'marker'} ? 'set' : 'missing';
	printf "  latest appointment day: %s\n",
		(defined $result->{'latest'} && length $result->{'latest'} ? $result->{'latest'} : 'none');
	printf "  rollup latest day: %s\n",
		(defined $result->{'rollup_latest'} && length $result->{'rollup_latest'} ? $result->{'rollup_latest'} : 'none');
	printf "  bogus rollup days: %d\n", ($result->{'bogus_days'} // 0);
	printf "  skipped (implausible instants): %d\n", ($result->{'implausible'} // 0);
	printf "  error: %s\n", $result->{'error'}
		if defined $result->{'error'} && length $result->{'error'};
}
else {
	printf "rolled up %d day(s), %d row(s), %d time-of-day row(s), %d skipped\n",
		($result->{'days'} // 0), ($result->{'rows'} // 0),
		($result->{'tod_rows'} // 0), ($result->{'skipped'} // 0);
	printf STDERR "rollup_refresh: %s\n", $result->{'error'}
		if defined $result->{'error'} && length $result->{'error'};
}
exit $exit;

sub usage {
	my ($code) = @_;
	my $text = <<'USAGE';
usage: rollup_refresh.pl [--full] [--days N] [--check] [--json]

  --full      rebuild every day from the appointment log (and clear bogus days)
  --days N    re-aggregate the last N house-zone days (default 2)
  --check     report whether the rollup is missing, ready or stale
  --json      print the result as JSON
  -h          this text

One pass over appointments_daily and appointments_timeofday: the jawncode tick
already refreshes the last two days, and this backfills, widens the window, or
checks the result. An instant outside 2000-01-01..now+365days is skipped and
reported; the time-of-day rollup counts only past starts.
USAGE
	print { $code ? *STDERR : *STDOUT } $text;
	exit $code;
}

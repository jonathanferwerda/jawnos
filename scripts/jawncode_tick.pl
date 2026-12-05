#!/usr/bin/perl
# jawncode_tick.pl - one scheduler tick for the active jawncode definitions.
#
#   perl scripts/jawncode_tick.pl [--now EPOCH_MS|ISO_UTC] [--json]
#
# This is the cron/daemon entry point, not a daemon: it asks for one tick and
# exits. A caller that wants a cadence runs it from cron, a systemd timer, or
# the future supervisor. Nothing here starts a loop or a background process.
#
# The tick loads the active definitions, decides due with the closed term VM on
# the house's wall clock, claims the occurrence in the synced
# `__president/jawncode_last_run` setting, and runs the definition through the
# Guide's executor with `resume` so an approved write list runs. A refused
# step, an unbound required slot, a malformed schedule or a missing fingerprint
# is reported rather than executed.
#
# Exit: 0 the tick completed with no errors, 1 the tick reported an error,
# 2 usage. `--json` prints the tick's structure; the human form names each
# fired, skipped and failed item.
use strict;
use warnings;
use utf8;

use FindBin qw($RealBin);
use Getopt::Long qw(GetOptions);
use JSON::PP ();
use Time::Local ();

my %opt;
GetOptions(\%opt, 'now=s', 'json', 'help|h') or usage(2);
usage(0) if $opt{'help'};

my $now;
if (defined $opt{'now'} && length $opt{'now'}) {
	$now = parse_now($opt{'now'});
	unless (defined $now) {
		print STDERR "jawncode_tick: --now wants epoch milliseconds or YYYY-MM-DDTHH:MM:SSZ\n";
		exit 2;
	}
}

chdir "$RealBin/.." or die "jawncode_tick: cannot find the jawnos root: $!\n";
# A bare script returns the app instead of starting a server.
$ENV{'PURPOSE'} = '';
eval { require './perl/Manager.pl'; 1 }
	or die "jawncode_tick: no house here (config.json?): $@\n";

my %args = defined $now ? (now => $now) : ();
my $result = eval { subs::jawncode_vm_tick(%args) };
unless (ref $result eq 'HASH') {
	print STDERR 'jawncode_tick: the tick could not run: ' . ($@ || 'unknown error') . "\n";
	exit 1;
}

if ($opt{'json'}) {
	print JSON::PP->new->canonical->pretty->encode($result);
	print "\n";
	exit($result->{'ok'} ? 0 : 1);
}

my $zone = $result->{'zone'} // eval { subs::clock_zone_house() } // 'UTC';
my $stamp = eval { subs::clock_zone_text($result->{'now'}, $zone, '%Y-%m-%d %H:%M:%S %Z') } // '';
printf "jawncode tick at %s (%s)\n", (length $stamp ? $stamp : $result->{'now'}), $zone;
foreach my $f (@{ $result->{'fired'} || [] }) {
	printf "  fired   %-28s %s\n", $f->{'name'},
		($f->{'ok'} ? ($f->{'speech'} // 'ok') : ('FAILED: ' . ($f->{'error'} // 'unknown error')));
}
foreach my $s (@{ $result->{'skipped'} || [] }) {
	printf "  skipped %-28s %s\n", $s->{'name'}, $s->{'reason'};
}
foreach my $e (@{ $result->{'errors'} || [] }) {
	printf "  error   %-28s %s\n", ($e->{'name'} // ''), ($e->{'error'} // 'unknown error');
}
printf "  %d fired, %d skipped, %d error(s)\n",
	scalar @{ $result->{'fired'} || [] },
	scalar @{ $result->{'skipped'} || [] },
	scalar @{ $result->{'errors'} || [] };
exit($result->{'ok'} ? 0 : 1);

sub parse_now {
	my ($text) = @_;
	$text = '' unless defined $text;
	$text =~ s/^\s+|\s+$//g;
	return int($text) if $text =~ /^\d+$/;
	if ($text =~ /^(\d{4})-(\d{2})-(\d{2})[T ](\d{2}):(\d{2})(?::(\d{2}))?(?:Z|[+-]00:?00)?$/) {
		my ($y, $mo, $d, $h, $mi, $s) = ($1, $2, $3, $4, $5, $6 // 0);
		my $epoch = eval { Time::Local::timegm($s, $mi, $h, $d, $mo - 1, $y) };
		return defined $epoch ? $epoch * 1000 : undef;
	}
	return undef;
}

sub usage {
	my ($code) = @_;
	my $text = <<'USAGE';
usage: jawncode_tick.pl [--now EPOCH_MS|YYYY-MM-DDTHH:MM:SSZ] [--json]

  --now   the instant to tick at; default is now (subs::rightNow)
  --json  print the tick result as JSON
  -h      this text

One tick: decide due on the house clock, claim the occurrence, run it through
the Guide's definition executor. No loop, no daemon.
USAGE
	print { $code ? *STDERR : *STDOUT } $text;
	exit $code;
}

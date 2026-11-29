#!/usr/bin/perl
# Read the manager log's remote input probe lines and show where the time goes.
#
# The panel's Trace input box makes the target stamp receive and apply around a
# batch, and the sender stamp send and ack. The sender logs
# `remote input probe source {...}` and the target logs
# `remote input probe target {...}`. This script reports durations, not clock
# differences across machines: end-to-end and apply are both durations, and the
# hop outside the target is the end-to-end minus the target's own apply.
#
# Run it on the machine whose panel you used (the sender); its log already
# carries the target's apply duration from the ack. Run it on the target to see
# that machine's half alone.
use strict;
use warnings;
use feature 'signatures';
no warnings 'experimental::signatures';

use FindBin;
use lib "$FindBin::Bin/../lib";
use Getopt::Long qw(GetOptions);
use Mojo::JSON qw(decode_json encode_json);

sub usage {
	return <<'TEXT';
Usage: perl scripts/remote_input_probe.pl [options]

  --file PATH    manager log (default ~/manager.log)
  --tail N       only the last N probe rows
  --since N      only rows from the last N minutes
  --json         print the parsed rows as JSON lines
  --help         this text

Tick Trace input in the Network app's Remote Machines accordion, move and type
on the controlling machine, then run this on the sender (its log carries both
ends from the ack) or on the target (its own half).
TEXT
}

my $file = ($ENV{'HOME'} ? "$ENV{'HOME'}/manager.log" : 'manager.log');
my $tail = 0;
my $since = 0;
my $as_json = 0;
my $help = 0;
GetOptions(
	'file=s' => \$file,
	'tail=i' => \$tail,
	'since=i' => \$since,
	'json' => \$as_json,
	'help' => \$help,
) or do { print STDERR usage(); exit 2; };
if ($help) { print usage(); exit 0; }

open my $fh, '<', $file or die "remote_input_probe: cannot read $file: $!\n";
my @rows;
while (my $line = <$fh>) {
	next unless $line =~ /remote input probe (source|target)\s+(\{.*\})\s*$/;
	my ($side, $json) = ($1, $2);
	my $row = eval { decode_json($json) };
	next unless ref $row eq 'HASH';
	$row->{'side'} = $side;
	push @rows, $row;
}
close $fh;

if ($since > 0) {
	my $cut = time * 1000 - $since * 60 * 1000;
	@rows = grep { ($_->{'at'} || 0) >= $cut } @rows;
}
@rows = @rows[-$tail .. -1] if $tail > 0 && @rows > $tail;

if ($as_json) {
	foreach my $row (@rows) { print encode_json($row), "\n"; }
	exit 0;
}

my @source = grep { $_->{'side'} eq 'source' } @rows;
my @target = grep { $_->{'side'} eq 'target' } @rows;

if (!@rows) {
	print "remote_input_probe: no probe rows in $file\n";
	print "Tick Trace input in the Remote Machines accordion and move or type first.\n";
	exit 0;
}

sub sorted_numbers {
	my (@values) = @_;
	return [ sort { $a <=> $b } grep { defined $_ && $_ =~ /^-?\d+(?:\.\d+)?$/ } @values ];
}

sub pct {
	my ($list, $p) = @_;
	return undef unless @{$list};
	return $list->[ int((@{$list} - 1) * $p) ];
}

sub statline {
	my ($label, $values, $unit) = @_;
	my $list = sorted_numbers(@{$values});
	return sprintf("%-22s (none)\n", $label) unless @{$list};
	my $sum = 0;
	$sum += $_ for @{$list};
	my $p50 = pct($list, 0.5);
	my $p95 = pct($list, 0.95);
	return sprintf("%-22s p50 %d  p95 %d  max %d %s  (n=%d, mean %.1f)\n",
		$label, int($p50), int($p95), int($list->[-1]), $unit, scalar(@{$list}), $sum / @{$list});
}

my @e2e = map { $_->{'e2e'} } grep { defined $_->{'e2e'} } @source;
my @rtt = map { $_->{'rtt'} } grep { defined $_->{'rtt'} } @source;
my @apply = map { $_->{'apply'} } grep { defined $_->{'apply'} } @source;
# A target log has recv and done rather than the sender's computed apply.
foreach my $row (@target) {
	next unless defined $row->{'recv'} && defined $row->{'done'};
	push @apply, $row->{'done'} - $row->{'recv'};
}
my @network = map { $_->{'network'} } grep { defined $_->{'network'} } @source;
my @local = map { ($_->{'e2e'} // 0) - ($_->{'rtt'} // 0) } grep { defined $_->{'e2e'} && defined $_->{'rtt'} } @source;

print "remote_input_probe: $file\n";
print sprintf("samples: %d source, %d target\n", scalar(@source), scalar(@target));
print statline('end-to-end', \@e2e, 'ms');
print statline('manager round trip', \@rtt, 'ms');
print statline('other machine apply', \@apply, 'ms');
print statline('outside apply', \@network, 'ms');
print statline('browser to manager', \@local, 'ms');

# The movement ratio is the 2/3 check: the raw distance across this screen and
# the scaled distance across the target screen should be the same fraction.
my @moves = grep { defined $_->{'sw'} && $_->{'sw'} } @source;
if (@moves) {
	my $raw = 0;
	my $sent = 0;
	foreach my $row (@moves) {
		$raw += abs($row->{'rdx'} // 0) + abs($row->{'rdy'} // 0);
		$sent += abs($row->{'dx'} // 0) + abs($row->{'dy'} // 0);
	}
	my $last = $moves[-1];
	print sprintf("movement: raw %d px / sent %d px; source %sx%s, target %sx%s\n",
		$raw, $sent, $last->{'sw'} // 0, $last->{'sh'} // 0, $last->{'tw'} // 0, $last->{'th'} // 0);
	if (($last->{'sw'} || 0) && ($last->{'tw'} || 0)) {
		print sprintf("          source fraction %.2f, target fraction %.2f (they should match)\n",
			$raw / $last->{'sw'}, $sent / $last->{'tw'});
	}
}

my @slow = sort { ($b->{'e2e'} // 0) <=> ($a->{'e2e'} // 0) } grep { defined $_->{'e2e'} } @source;
if (@source) {
	my $keys = 0;
	$keys += ($_->{'keys'} // 0) for @source;
	my $types = 0;
	$types += ($_->{'types'} // 0) for @source;
	print "keyboard: $keys key event(s), $types typed string(s) across " . scalar(@source) . " batch(es)\n";
}
if (@slow) {
	print "slowest end-to-end:\n";
	my $last = $#slow < 4 ? $#slow : 4;
	for my $row (@slow[0 .. $last]) {
		print sprintf("  id %s  e2e %sms  rtt %sms  apply %sms  events %s\n",
			$row->{'id'} // '?', $row->{'e2e'} // '?', $row->{'rtt'} // '?',
			$row->{'apply'} // '?', $row->{'n'} // '?');
	}
}

exit 0;

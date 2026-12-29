#!/usr/bin/perl
# Stream the Manager's clock state to the native engine Clock screen and take
# its action lines back.
#
# One raw clock-state JSON line is written to stdout at start and again only
# when the state changes (or when an action asks for a refresh). Action lines
# arrive on stdin, one JSON object per line, e.g. the Refresh button's
#     {"type":"action","revision":1,"kind":"press","target":"refresh","value":"clock.refresh"}
#
#   perl scripts/engine_clock_bridge.pl [--interval-ms N] [--once]
#                                        [--state-command CMD]
#
# The state comes from the same subs::clock_state() that GET /manager/clock/state
# renders. --state-command swaps the source for a command's stdout, so tests and
# other callers can drive it without the live Manager DB.
use strict;
use warnings;

use Cwd qw(abs_path);
use FindBin;
use IO::Select ();
use JSON::PP ();
use Time::HiRes ();

# Bridge output is arbitrary Unicode; layer encodes character strings on the way out.
binmode(STDOUT, ':encoding(UTF-8)');
binmode(STDERR, ':encoding(UTF-8)');

my %opt = (interval_ms => 5000);
while (@ARGV) {
	my $arg = shift @ARGV;
	if ($arg eq '--once') {
		$opt{once} = 1;
	} elsif ($arg eq '--interval-ms') {
		my $value = shift @ARGV;
		die "engine_clock_bridge: --interval-ms needs a number\n"
			if !defined $value || $value !~ /^\d+$/;
		$opt{interval_ms} = $value < 200 ? 200 : $value;
	} elsif ($arg eq '--state-command') {
		my $value = shift @ARGV;
		die "engine_clock_bridge: --state-command needs a command\n"
			if !defined $value || !length $value;
		$opt{state_command} = $value;
	} elsif ($arg eq '--help') {
		print "usage: perl scripts/engine_clock_bridge.pl [--interval-ms N] [--once] [--state-command CMD]\n";
		exit 0;
	} else {
		die "engine_clock_bridge: unknown argument: $arg\n";
	}
}

if (!defined $opt{state_command}) {
	my $root = $ENV{'JAWNOS_ROOT'} || abs_path("$FindBin::Bin/..");
	chdir $root or die "engine_clock_bridge: no jawnos tree at $root: $!\n";
	# A bare script is not a Manager worker; Manager.pl returns the app object.
	$ENV{PURPOSE} = '';
	require './perl/Manager.pl';
}

my $json = JSON::PP->new->canonical;    # encoder for characters printed to STDOUT
my $json_in = JSON::PP->new->utf8;       # decoder for raw byte input (pipe, stdin)

sub state_line {
	if (defined $opt{state_command}) {
		open(my $fh, '-|', 'sh', '-c', $opt{state_command})
			or return undef;
		local $/;
		my $raw = <$fh>;
		close $fh or return undef;
		my $decoded = eval { $json_in->decode($raw) };
		return undef if $@ || !defined $raw;
		return $json->encode($decoded);
	}
	my $state = &subs::clock_state();
	return undef if !defined $state;
	return $json->encode($state);
}

my $last;
sub emit_state {
	my ($force) = @_;
	my $line = state_line();
	return if !defined $line;
	if ($force || !defined $last || $line ne $last) {
		print STDOUT $line, "\n";
		STDOUT->flush();
		$last = $line;
		return 1;
	}
	return 0;
}

emit_state(1);
exit 0 if $opt{once};

my $interval = $opt{interval_ms} / 1000;
my $select = IO::Select->new(\*STDIN);
my $buffer = '';

while (1) {
	my @ready = $select->can_read($interval);
	if (!@ready) {
		emit_state(0);
		next;
	}
	my $chunk;
	my $read = sysread(\*STDIN, $chunk, 4096);
	if (!defined $read) {
		next if $!{EINTR};
		last;
	}
	last if $read == 0;    # stdin closed: the engine has gone away
	$buffer .= $chunk;
	while ($buffer =~ s/^(.*?)\r?\n//) {
		my $line = $1;
		next if $line =~ /^\s*$/;
		my $message = eval { $json_in->decode($line) };
		next if $@ || ref($message) ne 'HASH';
		my $value  = defined $message->{'value'}  ? $message->{'value'}  : '';
		my $target = defined $message->{'target'} ? $message->{'target'} : '';
		if ($value eq 'clock.refresh' || $target eq 'refresh') {
			emit_state(1);
		}
	}
}

exit 0;

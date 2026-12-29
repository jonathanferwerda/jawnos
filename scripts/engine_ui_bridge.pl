#!/usr/bin/perl
# Stream a Manager protocol screen's UiState lines to an engine process and take
# its UiAction lines back.
#
# One `state` protocol line is written to stdout at start and again only when
# the rendered screen changes (or when an action asks for a refresh):
#     {"type":"state","app":"clock","title":"Clock","revision":1,"items":[...]}
# Action lines arrive on stdin, one JSON object per line, e.g.
#     {"type":"action","revision":1,"kind":"press","target":"refresh","value":"clock.refresh"}
#
#   perl scripts/engine_ui_bridge.pl [--app NAME] [--width N] [--height N]
#                                    [--interval-ms N] [--once]
#                                    [--state-command CMD]
#
# The screen definition is the Manager's own registry (subs::ui_protocol_state /
# subs::ui_protocol_action in lib/JawnOS/Domain/UiProtocol.pm), the same one the
# generic Manager route serves. --state-command swaps the app's live state source
# for a command's stdout, so tests and other callers can drive it without the
# live Manager DB.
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

$SIG{'PIPE'} = 'IGNORE';    # a vanished engine shows up as a write error, not a signal

my %opt = (app => 'clock', width => 480, height => 320, interval_ms => 1000);
while (@ARGV) {
	my $arg = shift @ARGV;
	if ($arg eq '--once') {
		$opt{'once'} = 1;
	} elsif ($arg eq '--app') {
		my $value = shift @ARGV;
		die "engine_ui_bridge: --app needs a name\n" if !defined $value || !length $value;
		$opt{'app'} = $value;
	} elsif ($arg eq '--width') {
		my $value = shift @ARGV;
		die "engine_ui_bridge: --width needs a number\n"
			if !defined $value || $value !~ /^\d+$/ || $value < 240 || $value > 4096;
		$opt{'width'} = int($value);
	} elsif ($arg eq '--height') {
		my $value = shift @ARGV;
		die "engine_ui_bridge: --height needs a number\n"
			if !defined $value || $value !~ /^\d+$/ || $value < 180 || $value > 4096;
		$opt{'height'} = int($value);
	} elsif ($arg eq '--interval-ms') {
		my $value = shift @ARGV;
		die "engine_ui_bridge: --interval-ms needs a number\n"
			if !defined $value || $value !~ /^\d+$/;
		$opt{'interval_ms'} = $value < 200 ? 200 : $value;
	} elsif ($arg eq '--state-command') {
		my $value = shift @ARGV;
		die "engine_ui_bridge: --state-command needs a command\n"
			if !defined $value || !length $value;
		$opt{'state_command'} = $value;
	} elsif ($arg =~ m{^--h(elp)?$}) {
		print "usage: perl scripts/engine_ui_bridge.pl [--app NAME] [--width N] [--height N]\n";
		print "                                       [--interval-ms N] [--once] [--state-command CMD]\n";
		exit 0;
	} else {
		die "engine_ui_bridge: unknown argument: $arg\n";
	}
}

my $root = $ENV{'JAWNOS_ROOT'} || abs_path("$FindBin::Bin/..");
unshift @INC, "$root/lib" if -d "$root/lib";
require JawnOS::Domain::Loader;

if (!subs::ui_protocol_known($opt{'app'})) {
	print STDERR "engine_ui_bridge: unknown app '$opt{'app'}'\n";
	exit 2;
}

if (!defined $opt{'state_command'} && !subs::ui_protocol_local($opt{'app'})) {
	chdir $root or die "engine_ui_bridge: no jawnos tree at $root: $!\n";
	# A bare script is not a Manager worker; Manager.pl returns the app object.
	$ENV{PURPOSE} = '';
	require './perl/Manager.pl';
}

my $json = JSON::PP->new->canonical;    # encoder for characters printed to STDOUT
my $json_in = JSON::PP->new->utf8;       # decoder for raw byte input (pipe, stdin)
my $revision = 0;
my $last_signature;

sub read_raw_state {
	return undef unless defined $opt{'state_command'};
	open(my $fh, '-|', 'sh', '-c', $opt{'state_command'}) or return {};
	my $raw = do { local $/; <$fh> };
	close $fh;
	return {} if !defined $raw || !length $raw;
	my $decoded = eval { $json_in->decode($raw) };
	return ref($decoded) eq 'HASH' ? $decoded : {};
}

sub fresh_state {
	my $raw = read_raw_state();
	return subs::ui_protocol_state($opt{'app'}, $opt{'width'}, $opt{'height'}, $raw, $revision + 1);
}

# Write one state line when the rendered screen changed (or always with force).
# Returns 1 when written, 0 when unchanged, -1 when the engine closed the pipe.
sub emit_state {
	my ($force) = @_;
	my $state = fresh_state();
	return 0 unless ref $state eq 'HASH';
	my $signature = subs::ui_protocol_signature($state);
	return 0 if !$force && defined $last_signature && $signature eq $last_signature;
	$last_signature = $signature;
	$revision++;
	$state->{'revision'} = $revision;
	my $line = $json->encode($state);
	local $@;
	eval {
		print STDOUT $line, "\n";
		STDOUT->flush();
		1;
	} or return -1;
	return 1;
}

my $emitted = emit_state(1);
if ($opt{'once'}) {
	exit($emitted == 1 ? 0 : 1);
}

my $interval = $opt{'interval_ms'} / 1000;
my $select = IO::Select->new(\*STDIN);
my $buffer = '';

while (1) {
	my @ready = $select->can_read($interval);
	if (!@ready) {
		exit 0 if emit_state(0) == -1;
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
		next if $@ || ref $message ne 'HASH';
		my $type = defined $message->{'type'} ? $message->{'type'} : '';
		if ($type eq 'hello') {
			# Resend the current screen; answering hello would make the
			# engine's Bridge greet again.
			exit 0 if emit_state(1) == -1;
			next;
		}
		next if length $type && $type ne 'action';
		my $result = subs::ui_protocol_action($opt{'app'}, $message) || {};
		my $force = $result->{'force'} ? 1 : 0;
		if ($force || $result->{'handled'} || $result->{'changed'}) {
			exit 0 if emit_state($force) == -1;
		}
	}
}

exit 0;

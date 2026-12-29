#!/usr/bin/perl
# Stream the JawnOS compositor's window state to the native engine Coordinator
# screen and take its action lines back.
#
# One raw compositor-state JSON line is written to stdout at start and again
# only when the state changes (or when an action asks for a refresh). Action
# lines arrive on stdin, one JSON object per line, e.g.
#     {"type":"action","revision":1,"kind":"press","target":"click","value":"window.focus:page:window_10"}
#
#   perl scripts/engine_coordinator_bridge.pl [--socket PATH] [--interval-ms N]
#                                             [--once] [--state-command CMD]
#
# The state is the compositor's own `list` reply: desktop/compositor/ipc.c gives
# {"ok":true,"active_desk":N,"usable":[x,y,w,h],"windows":[...]}. The socket path
# follows the compositor's rule: --socket, then $JAWNOS_COMPOSITOR_SOCKET, then
# $XDG_RUNTIME_DIR/jawnos-compositor.sock, then /tmp/jawnos-compositor-$UID.sock.
# Nothing from Manager.pl is loaded, so the bridge lives across Manager restarts.
# --state-command swaps the source for a command's stdout, so tests and other
# callers can drive it without a running compositor.
use strict;
use warnings;

use IO::Select ();
use IO::Socket::UNIX ();
use Encode qw(encode);
use JSON::PP ();
use Socket ();
use Time::HiRes ();

# Bridge output is arbitrary Unicode; layer encodes character strings on the way out.
binmode(STDOUT, ':encoding(UTF-8)');
binmode(STDERR, ':encoding(UTF-8)');

$SIG{'PIPE'} = 'IGNORE';    # a vanished engine shows up as a write error, not a signal

my %opt = (interval_ms => 500);
while (@ARGV) {
	my $arg = shift @ARGV;
	if ($arg eq '--once') {
		$opt{once} = 1;
	} elsif ($arg eq '--socket') {
		my $value = shift @ARGV;
		die "engine_coordinator_bridge: --socket needs a path\n"
			if !defined $value || !length $value;
		$opt{socket} = $value;
	} elsif ($arg eq '--interval-ms') {
		my $value = shift @ARGV;
		die "engine_coordinator_bridge: --interval-ms needs a number\n"
			if !defined $value || $value !~ /^\d+$/;
		$opt{interval_ms} = $value < 200 ? 200 : $value;
	} elsif ($arg eq '--state-command') {
		my $value = shift @ARGV;
		die "engine_coordinator_bridge: --state-command needs a command\n"
			if !defined $value || !length $value;
		$opt{state_command} = $value;
	} elsif ($arg =~ m{^--h(elp)?$}) {
		print "usage: perl scripts/engine_coordinator_bridge.pl [--socket PATH] [--interval-ms N]\n";
		print "                                                [--once] [--state-command CMD]\n";
		exit 0;
	} else {
		die "engine_coordinator_bridge: unknown argument: $arg\n";
	}
}

my $json = JSON::PP->new->canonical;    # encoder for characters printed to STDOUT
my $json_in = JSON::PP->new->utf8;       # decoder for raw byte input (socket, pipe, stdin)

sub trim {
	my ($text) = @_;
	$text = '' if !defined $text;
	$text =~ s/^\s+|\s+$//g;
	return $text;
}

sub socket_path {
	return $opt{socket} if defined $opt{socket};
	my $explicit = trim($ENV{'JAWNOS_COMPOSITOR_SOCKET'});
	return $explicit if length $explicit;
	my $runtime = trim($ENV{'XDG_RUNTIME_DIR'});
	$runtime =~ s{/+$}{};
	return "$runtime/jawnos-compositor.sock" if length $runtime;
	return '/tmp/jawnos-compositor-' . ($< + 0) . '.sock';
}

sub note {
	my ($text) = @_;
	print STDERR "engine_coordinator_bridge: $text\n";
	return;
}

# One command per connection, one JSON line back (desktop/compositor/ipc.c).
sub ipc_request {
	my (@command) = @_;
	my $line = join ' ', grep { length } @command;
	return undef if !length $line;
	my $started = Time::HiRes::time();
	my $socket = IO::Socket::UNIX->new(
		Type    => Socket::SOCK_STREAM(),
		Peer    => socket_path(),
		Timeout => 2,
	) or do {
		note('socket ' . socket_path() . ': ' . ($! || 'connect failed'));
		return undef;
	};
	my $reply;
	{
		local $@;
		eval {
			$socket->autoflush(1);
			# raw socket gets UTF-8 bytes; no layer on the socket handle
			print $socket encode('UTF-8', $line), "\n";
			$reply = <$socket>;
			1;
		} or do {
			note($line . ' write failed: ' . ($@ || $! || 'closed'));
			$reply = undef;
		};
	}
	close $socket;
	if (!defined $reply) {
		my $ms = int((Time::HiRes::time() - $started) * 1000);
		note($line . ' got no reply after ' . $ms . 'ms');
		return undef;
	}
	my $decoded = eval { $json_in->decode($reply) };
	if ($@ || ref($decoded) ne 'HASH') {
		note($line . ' reply was not JSON');
		return undef;
	}
	return $decoded;
}

sub state_line {
	my $decoded;
	if (defined $opt{state_command}) {
		open(my $fh, '-|', 'sh', '-c', $opt{state_command}) or return undef;
		my $raw = do { local $/; <$fh> };
		close $fh or return undef;
		return undef if !defined $raw;
		$decoded = eval { $json_in->decode($raw) };
		return undef if $@ || ref($decoded) ne 'HASH';
	} else {
		$decoded = ipc_request('list');
		return undef if !defined $decoded;
	}
	return undef if !$decoded->{'ok'};
	return $json->encode($decoded);
}

my $last;
sub emit_state {
	my ($force) = @_;
	my $line = state_line();
	return 0 if !defined $line;
	return 0 if !$force && defined $last && $line eq $last;
	local $@;
	eval {
		print STDOUT $line, "\n";
		STDOUT->flush();
		1;
	} or do {    # the engine closed the pipe: it is gone
		$last = $line;
		return -1;
	};
	$last = $line;
	return 1;
}

# window ids are safe tokens: the compositor splits its commands on spaces.
sub safe_id {
	my ($id) = @_;
	return defined $id && $id =~ /^[A-Za-z0-9][A-Za-z0-9_.:@-]{0,63}$/ ? $id : undef;
}

# Map one engine action value to a compositor command line. Returns 1 when the
# action was handled, 0 when it is unknown (ignored), -1 when the engine died.
sub apply_action {
	my ($message) = @_;
	my @keys;
	for my $key ($message->{'value'}, $message->{'target'}) {
		$key = trim($key);
		next if !length $key;
		push @keys, $key if !grep { $_ eq $key } @keys;
	}
	return 0 if !@keys;
	for my $key (@keys) {
		if ($key eq 'coordinator.refresh') {
			return emit_state(1) == -1 ? -1 : 1;
		}
		if ($key =~ m{^window\.focus:page:(.+)$}) {
			my $id = safe_id($1) or next;
			my $reply = ipc_request('page-focus', $id);
			note("page-focus $id refused: " . (ref($reply) eq 'HASH' && $reply->{'error'} ? $reply->{'error'} : 'no reply'))
				if !ref($reply) || !$reply->{'ok'};
			return 1;
		}
		if ($key =~ m{^window\.focus:native:(\d+)$}) {
			my $reply = ipc_request('focus', $1);
			note("focus $1 refused: " . (ref($reply) eq 'HASH' && $reply->{'error'} ? $reply->{'error'} : 'no reply'))
				if !ref($reply) || !$reply->{'ok'};
			return 1;
		}
		if ($key =~ m{^desk\.set:(\d+)$}) {
			my $reply = ipc_request('desk', $1);
			note("desk $1 refused: " . (ref($reply) eq 'HASH' && $reply->{'error'} ? $reply->{'error'} : 'no reply'))
				if !ref($reply) || !$reply->{'ok'};
			return 1;
		}
		if ($key =~ m{^coordinator\.cycle:(1|-1)$}) {
			my $reply = ipc_request('cycle', $1);
			note("cycle $1 refused: " . (ref($reply) eq 'HASH' && $reply->{'error'} ? $reply->{'error'} : 'no reply'))
				if !ref($reply) || !$reply->{'ok'};
			return 1;
		}
	}
	return 0;
}

my $emitted = emit_state(1);
if ($opt{once}) {
	exit($emitted == 1 ? 0 : 1);
}

my $interval = $opt{interval_ms} / 1000;
my $select = IO::Select->new(\*STDIN);
my $buffer = '';

while (1) {
	my @ready = $select->can_read($interval);
	if (!@ready) {
		last if emit_state(0) == -1;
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
		next if defined $message->{'type'} && $message->{'type'} ne 'action';
		last if apply_action($message) == -1;
	}
}

exit 0;

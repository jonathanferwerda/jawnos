#!/usr/bin/perl
# tests-for: lib/JawnOS/Domain/Sync.pm lib/JawnOS/Domain/Loader.pm
# covers:    the Perl local jawnqld Peer=13 client: Hello session/token framing,
#            the authenticated Peer frame carrying a raw JQPEER1 envelope, the
#            raw reply envelope, and Error/connect failures.

use strict;
use warnings;
use utf8;
no warnings 'once';

use FindBin;
use lib "$FindBin::Bin/../lib", "$FindBin::Bin/lib", "t/lib";
use Test::More;
use File::Temp qw(tempdir);
use POSIX ();
use IO::Socket::UNIX;
use Socket qw(SOCK_STREAM);

require JawnOS::Domain::Sync;

ok(defined &subs::sync_jawnql_peer_envelope_local, 'Domain::Sync defines the local peer envelope proxy');

sub enc_frame {
	my ($opcode, $id, $payload) = @_;
	return pack('V', length $payload) . pack('C', $opcode) . pack('C', 0)
		. pack('v', 0) . pack('V', $id) . $payload;
}

sub read_exact {
	my ($fh, $len) = @_;
	my $buf = '';
	while (length($buf) < $len) {
		my $chunk = '';
		my $n = sysread($fh, $chunk, $len - length($buf));
		return undef unless defined $n && $n > 0;
		$buf .= $chunk;
	}
	return $buf;
}

sub read_frame {
	my ($fh) = @_;
	my $head = read_exact($fh, 12);
	return () unless defined $head;
	my ($len, $op, $flags, $res, $id) = unpack('VCCvV', $head);
	my $payload = $len ? read_exact($fh, $len) : '';
	return () unless defined $payload;
	return ($op, $payload, $id);
}

my $sid = 4815;
my $token = '0123456789abcdef';
my $auth = pack('Q<', $sid) . $token;

# Run one fake jawnqld connection on a temp Unix socket, then call the client
# against it. Returns ($reply, $error, child exit code).
sub with_server {
	my ($handler, $envelope) = @_;
	my $dir = tempdir(CLEANUP => 1);
	my $sock_path = "$dir/jawnqld.sock";
	my $ready = "$dir/ready";
	my $pid = fork();
	die "fork: $!" unless defined $pid;
	if (!$pid) {
		my $srv = IO::Socket::UNIX->new(Type => SOCK_STREAM, Local => $sock_path, Listen => 1)
			or POSIX::_exit(90);
		$srv->autoflush(1);
		open(my $rf, '>', $ready);
		close $rf if $rf;
		my $conn = $srv->accept() or POSIX::_exit(91);
		binmode $conn;
		$conn->autoflush(1);
		my $ok = eval { $handler->($conn); 1 };
		close $conn;
		close $srv;
		POSIX::_exit($ok ? 0 : 92);
	}
	for (1 .. 300) { last if -e $ready; select(undef, undef, undef, 0.01); }
	my ($reply, $err) = subs::sync_jawnql_peer_envelope_local($envelope,
		socket => $sock_path, timeout => 3);
	waitpid($pid, 0);
	return ($reply, $err, $? >> 8);
}

my $read_hello = sub {
	my ($conn) = @_;
	my ($op, $body) = read_frame($conn);
	die "expected Hello, got opcode $op" unless $op == 1;
	my ($nlen) = unpack('v', $body);
	my $name = substr($body, 2, $nlen);
	my ($ver) = unpack('v', substr($body, 2 + $nlen, 2));
	die "hello name=$name version=$ver" unless $name eq 'jawnos-sync' && $ver == 1;
	print $conn enc_frame(6, 1, $auth);
};

# 1. Success: Hello -> authenticated Peer frame -> raw reply envelope -> Bye.
my ($reply, $err, $child) = with_server(sub {
	my ($conn) = @_;
	$read_hello->($conn);
	my ($op, $body, $id) = read_frame($conn);
	die "expected Peer, got opcode $op" unless $op == 13 && $id == 2;
	die 'auth prefix mismatch' unless length($body) >= 24 && substr($body, 0, 24) eq $auth;
	die 'envelope mismatch' unless substr($body, 24) eq "JQPEER1\0REQUEST";
	print $conn enc_frame(6, 2, "JQPEER1\0REPLY");
	my ($bop, $bbody) = read_frame($conn);
	die "expected Bye, got opcode $bop" unless $bop == 8 && substr($bbody, 0, 24) eq $auth;
}, "JQPEER1\0REQUEST");
is($child, 0, 'fake jawnqld saw Hello, the authenticated Peer frame and Bye');
is($err, '', 'the local proxy reports no error');
is($reply, "JQPEER1\0REPLY", 'the raw reply envelope is returned unchanged');

# 2. An Error frame is parsed into a stable code and message.
($reply, $err, $child) = with_server(sub {
	my ($conn) = @_;
	$read_hello->($conn);
	my ($op) = read_frame($conn);
	die "expected Peer, got opcode $op" unless $op == 13;
	print $conn enc_frame(7, 2, "SVC_SHUNNED\0peer identity is shunned");
	my ($bop) = read_frame($conn);
	die 'expected Bye after the error' unless $bop == 8;
}, "JQPEER1\0REQUEST");
is($child, 0, 'fake jawnqld saw the refusal and Bye');
ok(!defined $reply, 'an Error frame returns no reply envelope');
like($err, qr/^SVC_SHUNNED: peer identity is shunned/, 'the service error code and message are reported');

# 3. A missing daemon and an empty envelope fail cleanly.
my $dir = tempdir(CLEANUP => 1);
($reply, $err) = subs::sync_jawnql_peer_envelope_local("JQPEER1\0REQUEST",
	socket => "$dir/nothing.sock", timeout => 1);
ok(!defined $reply, 'an absent jawnqld returns no reply');
like($err, qr/cannot connect to jawnqld/, 'the connect failure names jawnqld');
($reply, $err) = subs::sync_jawnql_peer_envelope_local('', socket => "$dir/nothing.sock");
ok(!defined $reply && $err =~ /an envelope is required/, 'an empty envelope is refused before connecting');

done_testing();

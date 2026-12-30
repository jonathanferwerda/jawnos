#!/usr/bin/perl
# tests-for: lib/JawnOS/Domain/Sync.pm lib/JawnOS/Domain/Loader.pm
# covers:    the Perl leaf-originated jawnql slice 7 peer envelope sender
#            (sync_jawnql_peer_envelope_send): a signed-peer POST of one raw
#            JQPEER1 envelope to the far machine's /manager/jawnql/peer_envelope
#            route, the raw reply envelope, and the refusal/error shapes.

use strict;
use warnings;
use utf8;

use FindBin;
use lib "$FindBin::Bin/../lib", "$FindBin::Bin/lib", "t/lib";
use Test::More;
use File::Temp qw(tempdir);
use File::Slurp qw(read_file write_file);
use IO::Socket::INET;
use POSIX ();

require JawnOS::Domain::Sync;

ok(defined &subs::sync_jawnql_peer_envelope_send, 'Domain::Sync defines the outbound peer envelope sender');

my $dir = tempdir(CLEANUP => 1);
my $seq = 0;

# Run one fake peer Manager on a loopback plain-HTTP port, one request then
# exit: capture the raw bytes it received to $capture and answer $code/$body.
sub start_stub {
	my ($code, $type, $body, $capture) = @_;
	pipe(my $read, my $write) or die "pipe: $!";
	my $pid = fork();
	defined $pid or die "fork: $!";
	if (!$pid) {
		close $read;
		my $server = IO::Socket::INET->new(
			LocalAddr => '127.0.0.1', LocalPort => 0, Listen => 5, ReuseAddr => 1);
		POSIX::_exit(1) unless $server;
		print $write $server->sockport . "\n";
		close $write;
		$SIG{ALRM} = sub { POSIX::_exit(0) };
		alarm 20;
		while (my $conn = $server->accept) {
			$conn->autoflush(1);
			binmode $conn;
			my $raw = '';
			my $want;
			while (1) {
				my $chunk = '';
				my $n = sysread($conn, $chunk, 65536);
				last unless defined $n && $n > 0;
				$raw .= $chunk;
				if (!defined $want && $raw =~ /\r\n\r\n/) {
					my ($head) = split /\r\n\r\n/, $raw, 2;
					my $len = 0;
					$len = $1 if $head =~ /content-length:\s*(\d+)/i;
					$want = length($head) + 4 + $len;
				}
				last if defined $want && length($raw) >= $want;
			}
			write_file($capture, $raw) if defined $capture && length $capture;
			print $conn 'HTTP/1.1 ' . $code . "\r\n"
				. (defined $type && length $type ? "Content-Type: $type\r\n" : '')
				. 'Content-Length: ' . length($body) . "\r\n"
				. "Connection: close\r\n\r\n" . $body;
			close $conn;
			last;
		}
		POSIX::_exit(0);
	}
	close $write;
	my $port = <$read>;
	close $read;
	chomp $port if defined $port;
	return ($pid, $port);
}

# One outbound send against a stub. Returns ($reply, $error, $capture, $signed).
sub call_send {
	my ($code, $type, $body, $env) = @_;
	my $capture = "$dir/req_" . (++$seq) . '.bin';
	my ($pid, $port) = start_stub($code, $type, $body, $capture);
	ok($port, "the peer stub is listening ($code)");
	my $signed = '';
	local *subs::peer_sign_request = sub {
		my ($req) = @_;
		$signed = $req->method . ' ' . ($req->url->path // '');
		return 1;
	};
	my ($reply, $err) = subs::sync_jawnql_peer_envelope_send(undef, $env,
		url => "http://127.0.0.1:$port", signatorial => 'me-test', timeout => 5);
	kill 'TERM', $pid;
	waitpid($pid, 0);
	return ($reply, $err, $capture, $signed);
}

my $envelope = "JQPEER1\0" . pack('C', 1) . "push\0\x01\x02\x03payload\0";
my $reply_env = "JQPEER1\0" . pack('C', 2) . "ack\0\xff\xfe\0";

my ($reply, $err) = subs::sync_jawnql_peer_envelope_send(undef, '', url => 'http://127.0.0.1:1');
is($reply, undef, 'an empty envelope is refused before dialling');
like($err, qr/an envelope is required/, 'with a clear error');

($reply, $err) = subs::sync_jawnql_peer_envelope_send(undef, $envelope, signatorial => 'me-test');
is($reply, undef, 'a send with no peer and no URL is refused');
like($err, qr/a peer machine is required/, 'with a clear error');

# The happy path: the far route answers the raw reply envelope.
my ($ok_reply, $ok_err, $capture, $signed) = call_send('200 OK', 'application/octet-stream', $reply_env, $envelope);
is($ok_err, '', 'a successful send reports no error');
is($ok_reply, $reply_env, 'the raw reply envelope comes back byte for byte');
my $raw = read_file($capture);
like($raw, qr/^POST \/manager\/jawnql\/peer_envelope\?signatorial=me-test HTTP\/1\.1\r\n/,
	'the request is a POST to the peer route addressed with this machine signatorial');
like($raw, qr/^Content-Type: application\/octet-stream\r\n/m, 'the envelope body is sent as octet-stream');
like($raw, qr/JQPEER1\0\x01push\0\x01\x02\x03payload\0/s, 'and the raw envelope bytes are the body');
is($signed, 'POST /manager/jawnql/peer_envelope', 'the request is signed on the signed-peer rail');

# A shunned peer: the route renders a 200 text body, never an envelope.
my ($shun_reply, $shun_err) = call_send('200 OK', 'text/plain', 'SVC_SHUNNED: peer identity is shunned', $envelope);
is($shun_reply, undef, 'a shun body is not taken as an envelope');
like($shun_err, qr/^SVC_SHUNNED:/, 'the shun refusal is reported');

# The signed-peer gate refuses the request.
my ($gate_reply, $gate_err) = call_send('403 Forbidden', 'text/plain', 'denied', $envelope);
is($gate_reply, undef, 'a 403 is not an envelope');
like($gate_err, qr/signed-peer gate/, 'the gate refusal is named');

# The far jawnqld proxy failed (502 with the service error text).
my ($bad_reply, $bad_err) = call_send('502 Bad Gateway', 'text/plain', 'cannot connect to jawnqld', $envelope);
is($bad_reply, undef, 'a 502 is not an envelope');
like($bad_err, qr/cannot connect to jawnqld/, 'the service error text is reported');

# A 200 with nothing in it is not a valid reply envelope either.
my ($empty_reply, $empty_err) = call_send('200 OK', 'application/octet-stream', '', $envelope);
is($empty_reply, undef, 'an empty reply is refused');
like($empty_err, qr/empty envelope/, 'with a clear error');

# Nothing listening on the port is a plain transport failure.
my $probe = IO::Socket::INET->new(LocalAddr => '127.0.0.1', LocalPort => 0, Listen => 1, ReuseAddr => 1);
my $dead_port = $probe ? $probe->sockport : 0;
close $probe if $probe;
my ($dead_reply, $dead_err) = subs::sync_jawnql_peer_envelope_send(undef, $envelope,
	url => "http://127.0.0.1:$dead_port", signatorial => 'me-test', timeout => 2);
is($dead_reply, undef, 'an unreachable peer returns no envelope');
like($dead_err, qr/did not answer/, 'and reports the transport failure');

done_testing();

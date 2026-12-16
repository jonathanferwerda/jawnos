# tests-for: lib/JawnOS/Domain/Remote.pm lib/JawnOS/Manager/Part10.pm
# covers:    A peer ticket mint retries without a stale stored session cookie.

use strict;
use warnings;

use FindBin;
use lib "$FindBin::Bin/lib", "t/lib";
use Test::More;
use File::Slurp qw(read_file);
use IO::Socket::INET;
use POSIX ();
use JawnOSTest;

# remote_manager_ticket rides the stored peer session cookie. When that session
# is stale the peer answers its Gate's denial (403), and the mint used to give
# up even though the same request freshly signed is accepted by the ticket desk
# (the Dev machine's Go was denied on VM 103's house for exactly this). The
# helper must try the stored session, then retry once without its cookie.

# The stub answers a refusal to the first request and a ticket body to the
# second, so the only way to see the ticket is that the retry happened. The
# refusal comes in both shapes the peer sends: its Gate's 403 for a stale
# session, and the ticket desk's own 200 {"error":"denied"} for a session
# whose privilege is not house (the laptop-to-table Go that used to report
# "that machine is not ready" while the signed retry minted fine).
sub start_stub {
	my ($first_code, $first_body) = @_;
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
		my $n = 0;
		while (my $conn = $server->accept) {
			$conn->autoflush(1);
			my $request = <$conn>;
			next unless defined $request;
			$n++;
			my ($code, $body) = $n == 1
				? ($first_code, $first_body)
				: ('200 OK', '{"url":"https:\/\/hub.example:45545\/box_office\/x?s=y"}');
			print $conn "HTTP/1.1 $code\r\n"
				. 'Content-Length: ' . length($body) . "\r\n"
				. "Connection: close\r\n\r\n" . $body;
			close $conn;
			last if $n >= 2;
		}
		POSIX::_exit(0);
	}
	close $write;
	my $port = <$read>;
	close $read;
	chomp $port if defined $port;
	return ($pid, $port);
}

my ($pid, $port) = start_stub('403 Forbidden', 'denied');
ok($port, 'the ticket stub is listening');

# peer_sign_request needs this machine's key; the stub does not verify it.
local *subs::peer_sign_request = sub { };

my $url = "http://127.0.0.1:$port/manager/qrcode_generator?nic=hub.example";
my $ua = Mojo::UserAgent->new;
my $res = subs::peer_ticket_fetch($url, $ua);

ok($res, 'the helper returns a response');
is($res->code, 200, 'a stale-session 403 is retried without the cookie');
like($res->body, qr/box_office/, 'and the retry carries the ticket body');

kill 'TERM', $pid;
waitpid($pid, 0);

my ($pid2, $port2) = start_stub('200 OK', '{"error":"denied"}');
ok($port2, 'the denial stub is listening');
my $res2 = subs::peer_ticket_fetch("http://127.0.0.1:$port2/manager/qrcode_generator?nic=hub.example", Mojo::UserAgent->new);
ok($res2, 'the helper returns a response to a 200 denial');
like($res2->body, qr/box_office/, 'a 200 {"error":"denied"} is retried without the cookie, not taken as the ticket');
kill 'TERM', $pid2;
waitpid($pid2, 0);

# Retrying without the cookie must not also drop the certificate check. A caller
# whose rail verifies against the house CA hands that CA to the fresh agent; a
# rail with no CA keeps the old lenient call, so an unenrolled peer still mints.
my $verifying = Mojo::UserAgent->new;
$verifying->tls_options({ SSL_ca_file => '/tmp/house-ca-for-test.pem' });
my $secure = subs::peer_retry_useragent($verifying);
isa_ok($secure, 'Mojo::UserAgent', 'the retry agent');
ok(!$secure->insecure, 'the retry keeps verification when the caller had a CA');
is($secure->tls_options->{'SSL_ca_file'}, '/tmp/house-ca-for-test.pem', 'and carries the same CA file');

my $legacy = subs::peer_retry_useragent(Mojo::UserAgent->new);
ok($legacy->insecure, 'a rail with no CA keeps the lenient retry');

# A peer row whose fqdn is a loopback (the dev machine advertised its config
# domain 127.0.0.1) still has its public name in the house's device_hosts map.
# The ticket names that host; the map and the name preference are unit-tested
# in t/108-device-name.t. This pins the ticket path to the same helper.
my $part10 = read_file("$FindBin::Bin/../lib/JawnOS/Manager/Part10.pm");
like($part10, qr/my \$ticket_host = &subs::peer_public_host\(\$rm\)/,
	'the ticket host is the public name, not the literal the row was reached at');

done_testing();

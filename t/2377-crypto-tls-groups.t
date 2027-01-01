# tests-for: lib/JawnOS/Platform/TLS.pm perl/President.pl docs/crypto-profile.md
# covers:    Crypto profile S5. Every TLS listener offers an explicit group
#            list: X25519MLKEM768 first so a TLS 1.3 handshake is hybrid by
#            default, P-384 next as the interim prime curve, and the classical
#            X25519/P-256 kept for older clients. President.pl applies that list
#            to the server-side TLS defaults before the server processes fork, so
#            the listener negotiates X25519MLKEM768 by default and refuses a
#            client that offers only a group outside the list (P-521).

use strict;
use warnings;

use FindBin;
use lib "$FindBin::Bin/lib", "t/lib", "$FindBin::Bin/../lib";

use Test::More;
use File::Temp qw(tempdir);
use File::Slurp qw(read_file);
use IPC::Open3 qw(open3);
use POSIX qw(_exit);
use RepoSource;
use JawnOS::Platform::TLS;

my $root = repo_root();

# --- the list and where it is set -------------------------------------------
is(JawnOS::Platform::TLS::listener_group_list(),
	'X25519MLKEM768:P-384:X25519:P-256',
	'the listener group list puts X25519MLKEM768 first and P-384 next');

my $president = read_file("$root/perl/President.pl");
like($president, qr/JawnOS::Platform::TLS::apply_listener_groups\(\)/,
	'President applies the listener group list');
like($president, qr/apply_listener_groups\(\);[\s\S]*?&server_process\(/,
	'and does it before the server processes fork');

my $doc = read_file("$root/docs/crypto-profile.md");
like($doc, qr/X25519MLKEM768:P-384:X25519:P-256/,
	'docs/crypto-profile.md records the explicit group list');
like($doc, qr/Negotiated TLS1\.3 group:\s*X25519MLKEM768/,
	'and the measured s_client negotiation result');

# --- a real listener negotiates by the list ---------------------------------
SKIP: {
	skip 'openssl is not installed', 4 unless JawnOS::Platform::TLS::openssl();
	skip 'IO::Socket::SSL has no group list', 4
		unless eval { require IO::Socket::SSL; 1 }
			&& defined &Net::SSLeay::CTX_set1_groups_list;
	skip 'cannot fork a test listener', 4 unless eval { my $p = fork(); if (defined $p && !$p) { _exit(0) } waitpid($p, 0); 1 };

	my $dir = tempdir(CLEANUP => 1);
	my $made = JawnOS::Platform::TLS::ensure_local_cert(dir => $dir);
	skip 'could not make a test certificate', 4 unless $made->{'cert'} && -e $made->{'cert'};

	ok(JawnOS::Platform::TLS::apply_listener_groups(),
		'the group list applies to the server-side TLS defaults');

	my $probe = sub {
		my ($client_groups) = @_;
		pipe(my $rd, my $wr) or die $!;
		my $pid = fork();
		defined $pid or die $!;
		if (!$pid) {
			close $rd;
			$SIG{$_} = 'DEFAULT' for qw/INT TERM HUP CHLD/;
			my $server = IO::Socket::SSL->new(
				LocalAddr     => '127.0.0.1',
				LocalPort     => 0,
				Listen        => 2,
				ReuseAddr     => 1,
				SSL_server    => 1,
				SSL_cert_file => "$dir/fullchain.pem",
				SSL_key_file  => "$dir/privkey.pem",
			);
			unless ($server) { print {$wr} "ERR\n"; close $wr; _exit(1) }
			print {$wr} $server->sockport . "\n";
			close $wr;
			my $c = eval { $server->accept };
			if ($c) {
				print {$c} "HTTP/1.0 200 OK\r\nContent-Length: 2\r\n\r\nok";
				close $c;
			}
			_exit(0);
		}
		close $wr;
		chomp(my $port = <$rd>);
		close $rd;
		return '' if !defined $port || $port !~ /^\d+$/;

		my @cmd = (
			JawnOS::Platform::TLS::openssl(), 's_client',
			'-connect', "127.0.0.1:$port",
			'-servername', 'localhost',
		);
		push @cmd, ('-groups', $client_groups) if defined $client_groups && length $client_groups;
		my ($in, $out, $err);
		my $client = eval { open3($in, $out, $err, @cmd) };
		my $text = '';
		if ($client) {
			close $in;
			local $SIG{ALRM} = sub { die "timeout\n" };
			eval {
				alarm(10);
				$text .= my $o = do { local $/; <$out> } // '';
				alarm(0);
			};
			alarm(0);
			close $out;
			close $err if $err;
			waitpid($client, 0);
		}
		waitpid($pid, 0);
		return $text;
	};

	my $default = $probe->(undef);
	like($default, qr/Negotiated TLS1\.3 group:\s*X25519MLKEM768/,
		'a default client negotiates X25519MLKEM768 first');

	my $p384 = $probe->('P-384');
	like($p384, qr/Cipher is TLS_/,
		'a client offering only P-384 still connects');

	my $p521 = $probe->('P-521');
	unlike($p521, qr/Cipher is TLS_/,
		'a client offering only a group outside the list (P-521) is refused');

	my $legacy = $probe->('X25519');
	like($legacy, qr/Cipher is TLS_/,
		'a legacy X25519-only client still connects');
}

done_testing();

# tests-for: kernel/crates/j-dns/src/host.rs kernel/crates/j-dns/src/bin/jawnos_dnsd.rs kernel/crates/j-dns/Cargo.toml lib/JawnOS/Domain/Dns.pm docs/house-dns.md
# covers:    the house DNS :53 daemon (job 00001362, docs/house-dns.md): the
#            zone snapshot the Perl side publishes, the host responder over the
#            j-dns codec (split horizon, guest refusal, foreign-name SERVFAIL,
#            NXDOMAIN, FORMERR), and a real UDP socket round trip through the
#            built jawnos_dnsd binary.

use strict;
use warnings;

use Cwd qw(abs_path);
use File::Temp qw(tempdir);
use FindBin;
use lib "$FindBin::Bin/lib", "t/lib";
use Test::More;
use File::Slurp qw(read_file write_file);
use IO::Socket::INET;

require "$FindBin::Bin/../lib/JawnOS/Domain/Dns.pm";

my $root = abs_path("$FindBin::Bin/..");
my $host = read_file("$root/kernel/crates/j-dns/src/host.rs");
like($host, qr/pub fn handle_query\(/, 'the host responder is exported');
like($host, qr/pub fn serve_udp\(/, 'the UDP listener is exported');
like($host, qr/pub fn parse\(text: &str\) -> Result<ZoneSnapshot, String>/, 'the zone snapshot parser is exported');
like($host, qr/RCODE_SERVFAIL/, 'an out-of-house name fails with SERVFAIL');
like($host, qr/snapshot\.client_allowed\(client\)/, 'a non-roster client is refused before any lookup');
like($host, qr/AnswerPath::Lan => &entry\.a_lan,/, 'the LAN path answers the LAN address');
like($host, qr/AnswerPath::Vpn => &entry\.a_vpn,/, 'the VPN path answers the VPN address');
like($host, qr/the new snapshot did not parse/, 'a malformed publish keeps the previous zone');

my $bin = read_file("$root/kernel/crates/j-dns/src/bin/jawnos_dnsd.rs");
like($bin, qr/--zone FILE/, 'the daemon takes a zone snapshot file');
like($bin, qr/--bind/, 'and a bind address');

my $manifest = read_file("$root/kernel/crates/j-dns/Cargo.toml");
like($manifest, qr/^\[features\]$/m, 'the host half is behind a feature');
like($manifest, qr/^name = "jawnos_dnsd"$/m, 'the daemon binary is declared');

my $dns_pm = read_file("$root/lib/JawnOS/Domain/Dns.pm");
like($dns_pm, qr/^sub house_dns_zone_snapshot \{/m, 'the Perl side publishes the snapshot');
my $loader = read_file("$root/lib/JawnOS/Domain/Loader.pm");
like($loader, qr/house_dns_zone_snapshot/, 'the publisher sub is mapped in Loader.pm');

my $doc = read_file("$root/docs/house-dns.md");
like($doc, qr/jawnos_dnsd/, 'the design note names the daemon');

# The snapshot the publisher writes must parse in the daemon: the two agree on
# the format because the Perl test below feeds the Perl output to the binary.
my $zone = subs::house_dns_zone_build(
	[ { hostname => 'hub', ip => '127.0.0.1', tailnet_ip => '100.64.0.5', ws_port => '45545', signatorial => 'hub-sign' } ],
	{ ttl => 30 }
);
my $snapshot = subs::house_dns_zone_snapshot($zone);
like($snapshot, qr/^jpndns 1$/m, 'the snapshot names its format version');
like($snapshot, qr/^zone house\.internal$/m, 'and the house zone');
like($snapshot, qr/^client 127\.0\.0\.1$/m, 'and lists the roster addresses as clients');

sub find_exe {
	my ($name, @extra) = @_;
	my @dirs = split /:/, ($ENV{'PATH'} || '');
	push @dirs, @extra;
	for my $dir (@dirs) {
		next unless length $dir;
		return "$dir/$name" if -x "$dir/$name";
	}
	return '';
}
my $cargo = $ENV{'CARGO'} || find_exe('cargo', "$ENV{HOME}/.cargo/bin");

SKIP: {
	skip 'no cargo toolchain on this machine', 5 unless length $cargo;
	my $target = tempdir(CLEANUP => 1);
	local $ENV{'CARGO_TARGET_DIR'} = $target;
	local $ENV{'CARGO_BUILD_JOBS'} = 2;
	my $tests = `'$cargo' test --offline --manifest-path '$root/kernel/Cargo.toml' -p j-dns --features std 2>&1`;
	is($? >> 8, 0, 'cargo test -p j-dns --features std passes') or diag($tests);
	like($tests, qr/test result: ok\. [1-9]\d* passed; 0 failed/, 'the codec and host tests ran');
	like($tests, qr/handle_query_answers_the_house_name_on_the_arrival_path/, 'the arrival-path answer is covered');
	like($tests, qr/handle_query_refuses_a_guest_and_fails_foreign_names_cleanly/, 'and the guest/foreign refusals');

	my $built = `'$cargo' build --offline --manifest-path '$root/kernel/Cargo.toml' -p j-dns --features std --bin jawnos_dnsd 2>&1`;
	my $exe = "$target/debug/jawnos_dnsd";
	ok((-x $exe) && !($? >> 8), 'the jawnos_dnsd binary builds') or diag($built);

	SKIP: {
		skip 'the daemon binary did not build', 5 unless -x $exe;
		my $zone_file = "$target/zone.txt";
		write_file($zone_file, $snapshot);
		my $port = 15353;
		my $pid = fork();
		if (defined $pid && $pid == 0) {
			open(STDERR, '>>', "$target/daemon.log");
			exec($exe, '--zone', $zone_file, '--bind', "127.0.0.1:$port", '--max-queries', '1');
			exit 127;
		}
		my $sock = IO::Socket::INET->new(PeerAddr => '127.0.0.1', PeerPort => $port, Proto => 'udp', Timeout => 3);
		ok($sock, 'a UDP socket opened to the daemon') or diag(read_file("$target/daemon.log"));
		my $query = pack('n6', 0x1234, 0x0100, 1, 0, 0, 0) . "\x03hub\x05house\x08internal\x00" . pack('n2', 1, 1);
		sleep 1;
		$sock->send($query) if $sock;
		my $reply = '';
		if ($sock) {
			my $rin = '';
			vec($rin, fileno($sock), 1) = 1;
			my $n = select(my $rout = $rin, undef, undef, 3);
			$sock->recv($reply, 2048) if $n;
		}
		ok(length($reply) >= 12, 'the daemon answered the query over the wire') or diag(read_file("$target/daemon.log"));
		my ($id, $flags, $qd, $an) = unpack('n4', $reply);
		is($id, 0x1234, 'the reply echoes the query id');
		is($flags & 0x000F, 0, 'and answers NOERROR');
		like($reply, qr/\x64\x40\x00\x05$/, 'with the VPN address for a VPN-path client');
		$sock->close if $sock;
		if (defined $pid && $pid > 0) {
			kill 'TERM', $pid;
			waitpid($pid, 0);
		}
	}
}

done_testing();

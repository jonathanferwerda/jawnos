# tests-for: engine/crates/jawnos-vpnd/Cargo.toml engine/crates/jawnos-vpnd/src/lib.rs engine/crates/jawnos-vpnd/src/config.rs engine/crates/jawnos-vpnd/src/proto.rs engine/crates/jawnos-vpnd/src/status.rs engine/crates/jawnos-vpnd/src/transport.rs engine/crates/jawnos-vpnd/src/tun.rs engine/crates/jawnos-vpnd/src/main.rs engine/Cargo.toml scripts/jawnos_network.pl public/js/manager/network.js perl/help/topics_web.pl docs/home-vpn-engine.md docs/tailnet-parity.md
# covers:    job 00001318 Linux half: engine/crates/jawnos-vpnd speaks the landed
#            j-vpn framing/replay window, plans peer/exit routes for a Linux TUN,
#            reports status through scripts/jawnos_network.pl vpn_status as
#            `house`, and renders in the Network app's House VPN card. The crate
#            owns no cipher (CryptoSuite/HandshakeSuite seams), the Tunnel relay
#            seam reports pending until job 00001315, and `run` refuses to claim
#            a data plane before the hybrid suite is wired. Tests pin the source
#            shape, run the daemon unit tests, and exercise the status JSON
#            through scripts/jawnos_network.pl with a temporary status file.

use strict;
use warnings;

use FindBin;
use lib "$FindBin::Bin/lib", "t/lib";
use Test::More;
use File::Temp qw(tempdir);
use File::Slurp qw(read_file);
use JSON::PP ();
use RepoSource;

my $root = repo_root();
my $crate = "$root/engine/crates/jawnos-vpnd";
my $cargo_toml = read_file("$crate/Cargo.toml");
my $lib_rs = read_file("$crate/src/lib.rs");
my $config_rs = read_file("$crate/src/config.rs");
my $proto_rs = read_file("$crate/src/proto.rs");
my $status_rs = read_file("$crate/src/status.rs");
my $transport_rs = read_file("$crate/src/transport.rs");
my $tun_rs = read_file("$crate/src/tun.rs");
my $main_rs = read_file("$crate/src/main.rs");
my $engine_toml = read_file("$root/engine/Cargo.toml");
my $network = read_file("$root/scripts/jawnos_network.pl");
my $network_js = read_file("$root/public/js/manager/network.js");
my $help = read_file("$root/perl/help/topics_web.pl");
my $vpn_doc = read_file("$root/docs/home-vpn-engine.md");
my $parity_doc = read_file("$root/docs/tailnet-parity.md");

# --- the crate and its boundaries -------------------------------------------
like($cargo_toml, qr/j-vpn\s*=\s*\{\s*path\s*=\s*"\.\.\/\.\.\/\.\.\/kernel\/crates\/j-vpn"/,
	'the daemon speaks the landed j-vpn framing crate by path');
unlike($cargo_toml, qr/\b(?:aes-gcm|chacha20poly1305|ring|openssl)\b/,
	'and pulls no cipher crate of its own');
like($engine_toml, qr/"crates\/jawnos-vpnd"/,
	'engine/Cargo.toml lists the daemon crate in the workspace');
like($lib_rs, qr/CryptoSuite.*HandshakeSuite|HandshakeSuite.*CryptoSuite/s,
	'the lib doc puts crypto behind the j-vpn seams');
like($lib_rs, qr/pub mod config;.*pub mod proto;.*pub mod status;.*pub mod transport;.*pub mod tun;/s,
	'and exports the config, protocol, status, transport and TUN modules');

# --- TUN, routes and grants -------------------------------------------------
like($config_rs, qr/pub fn route_plan\(/ && qr/pub fn route_commands\(/ && qr/build_peer_table\(/,
	'the config module plans peer/exit routes and the bounded j-vpn peer table');
like($config_rs, qr/PeerGrant::new\(\)/ && qr/grant\.set_exit\(true\)/,
	'an exit peer carries the j-vpn exit grant');
like($config_rs, qr/"ip"\.into\(\).*"-4".*"route".*"replace"/s,
	'the route plan becomes ip -4 route replace commands');
like($config_rs, qr/PEER_ID_LEN \* 2/,
	'a peer id is a 64-character hex j-vpn identity');
like($tun_rs, qr/\/dev\/net\/tun/ && qr/TUNSETIFF/ && qr/IFF_TUN \| IFF_NO_PI/,
	'the TUN is an L3 /dev/net/tun device without packet-info headers');

# --- data framing and two-phase replay --------------------------------------
like($proto_rs, qr/parse_data_packet/ && qr/build_data_packet/ && qr/TAG_LEN/,
	'the data path uses the j-vpn data header and tag length');
like($proto_rs, qr/window\.peek\(header\.counter, header\.key_epoch\)\?;[\s\S]*?suite\.open[\s\S]*?window\.commit\(header\.counter, header\.key_epoch\)\?;/,
	'the replay window peeks before the open and commits only after authentication');
like($proto_rs, qr/struct FakeSuite[\s\S]*?#\[cfg\(test\)\]|#\[cfg\(test\)\][\s\S]*?struct FakeSuite/,
	'a test-only suite stands in for the AEAD seam');

# --- the transport seam and the honest control-only run ---------------------
like($transport_rs, qr/pub trait PacketTransport/ && qr/pub struct UdpTransport/ && qr/pub struct RelayTransport/,
	'the transport seam carries direct UDP and the Tunnel relay slot');
like($transport_rs, qr/fn available\(&self\) -> bool \{\s*false\s*\}[\s\S]*?Tunnel relay VPN channel is not wired yet/,
	'the relay seam reports pending instead of faking a send');
like($main_rs, qr/--control-only/ && qr/status\.running = false;[\s\S]*?status\.prepared = true;/,
	'a control-only start reports prepared, never running');
like($main_rs, qr/hybrid X25519 \+ ML-KEM-768 crypto suite is not wired/,
	'and run refuses to claim a data plane before the hybrid suite is wired');

# --- the Network script and page wiring -------------------------------------
like($network, qr/sub house_vpn_status \{[\s\S]*?present => 1,[\s\S]*?prepared =>/,
	'jawnos_network.pl reads the daemon status as the house VPN source');
like($network, qr/sub vpn_status \{[\s\S]*?house\s*=> house_vpn_status\(\),/,
	'vpn_status reports the house daemon beside tailscale, wireguard and openvpn');
unlike($network, qr/house_vpn_status[\s\S]*?'peer_id'\s*=>/,
	'and never forwards a peer key id from the status file');
like($network_js, qr/var house = vpn\.house \|\| \{\};[\s\S]*?network_vpn_house[\s\S]*?House VPN[\s\S]*?house\.running \? networkT\('Connected'\) : networkT\('Not running'\)/s,
	'the Network page renders a House VPN card from vpn.house');
like($help, qr/House VPN card shows its interface, address, exit peer and peers/s,
	'the network help topic describes the House VPN card');
like($vpn_doc, qr/engine\/crates\/jawnos-vpnd/,
	'docs\/home-vpn-engine.md records the Linux daemon crate');
like($parity_doc, qr/00001318/,
	'and the parity inventory notes the Linux half as real');

# --- the status file through scripts/jawnos_network.pl ----------------------
{
	my $tmp = tempdir(CLEANUP => 1);
	my $status_file = "$tmp/vpnd.json";
	my $empty_bin = "$tmp/bin";
	mkdir $empty_bin or die $!;
	open my $fh, '>', $status_file or die $!;
	print {$fh} JSON::PP->new->encode({
		present => JSON::PP::true, running => JSON::PP::true, prepared => JSON::PP::true,
		interface => 'jawnos0', mtu => 1420, listen => '0.0.0.0:51820',
		local_ip => '10.77.0.1/32', transport => 'udp', exit_node => 'ks5', crypto => 'pending',
		peers => [ { peer_id => 'aa' x 32, name => 'laptop', ip => '10.77.0.2', exit => JSON::PP::false, online => JSON::PP::true, transport => 'udp' } ],
		updated_at => 1798840000000,
	});
	close $fh;
	my $run = sub {
		local $ENV{JAWNOS_VPND_STATUS} = $status_file;
		local $ENV{PATH} = $empty_bin;
		open(my $out, '-|', $^X, "$root/scripts/jawnos_network.pl", 'vpn_status') or die $!;
		local $/;
		my $text = <$out>;
		close $out;
		return JSON::PP->new->decode($text // '');
	};
	my $answer = $run->();
	is($answer->{'ok'}, 1, 'vpn_status answers ok with the daemon status file');
	my $house = $answer->{'vpn'}->{'house'};
	is($house->{'present'}, 1, 'the house source is present');
	is($house->{'running'}, 1, 'and reports running');
	is($house->{'prepared'}, 1, 'with prepared');
	is($house->{'interface'}, 'jawnos0', 'and the interface name');
	is($house->{'local_ip'}, '10.77.0.1/32', 'and the local address');
	is($house->{'exit_node'}, 'ks5', 'and the exit peer');
	is($house->{'mtu'}, 1420, 'and the MTU');
	is(scalar @{$house->{'peers'}}, 1, 'and the peer row');
	is($house->{'peers'}->[0]->{'name'}, 'laptop', 'with its name');
	is($house->{'peers'}->[0]->{'ip'}, '10.77.0.2', 'and address');
	ok(!exists $house->{'peers'}->[0]->{'peer_id'}, 'the peer key id is not forwarded');

	unlink $status_file;
	my $absent = $run->();
	is_deeply($absent->{'vpn'}->{'house'}, { present => 0 },
		'a missing daemon status answers present => 0 without an error');
}

# --- the daemon unit tests --------------------------------------------------
{
	my $cargo = '';
	for my $dir (split /:/, ($ENV{PATH} // '')) {
		if (-x "$dir/cargo") { $cargo = "$dir/cargo"; last; }
	}
	$cargo ||= (-x "$ENV{HOME}/.cargo/bin/cargo" ? "$ENV{HOME}/.cargo/bin/cargo" : '');
	if (!$cargo) {
		skip 'no cargo toolchain on this machine', 1;
	}
	else {
		my $target = tempdir(CLEANUP => 1);
		local $ENV{CARGO_TARGET_DIR} = $target;
		local $ENV{CARGO_BUILD_JOBS} = 4;
		my $rc = system($cargo, 'test', '--offline', '-p', 'jawnos-vpnd', '--quiet', '--manifest-path', "$root/engine/Cargo.toml");
		is($rc, 0, 'cargo test -p jawnos-vpnd passes (framing, replay, TUN config, route plan, status, transport)');
	}
}

done_testing();

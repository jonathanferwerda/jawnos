# tests-for: kernel/crates/j-vpn-l3/Cargo.toml kernel/crates/j-vpn-l3/src/lib.rs kernel/crates/j-route/src/lib.rs kernel/crates/j-socket/src/lib.rs kernel/crates/j-core/Cargo.toml kernel/crates/j-core/src/selftest.rs kernel/Cargo.lock docs/j-kernel.md docs/home-vpn-engine.md
# covers:    J kernel L3 VPN interface (job 00001317, docs/home-vpn-engine.md
#            §8): the j-vpn-l3 crate (36-byte VPN wire header, replay window
#            peek/commit with a bounded counter jump, key slots through a
#            capability, peer prefix grants, exit-node default route,
#            NAT/DNAT boundary rules, bounded TUN queue, sized transport ring
#            and the PacketCrypto seam), j-route per-peer routes and exit
#            node, j-socket's sized VPN transport endpoint, the j-core
#            vpn_l3 QEMU selftest and the docs.

use strict;
use warnings;

use Cwd qw(abs_path);
use File::Temp qw(tempdir);
use FindBin;
use Test::More;
use File::Slurp qw(read_file);

my $root = abs_path("$FindBin::Bin/..");
my $script = "$root/scripts/j_kernel.pl";

# --- static contract --------------------------------------------------------

my $manifest = read_file("$root/kernel/crates/j-vpn-l3/Cargo.toml");
like($manifest, qr/^name = "j-vpn-l3"$/m, 'the j-vpn-l3 crate exists');
like($manifest, qr/^j-net = \{ path = "\.\.\/j-net" \}$/m, 'it depends on j-net for the outer UDP frame');
like($manifest, qr/^j-route = \{ path = "\.\.\/j-route" \}$/m, 'it depends on j-route for peer routes and the exit node');
like($manifest, qr/^j-socket = \{ path = "\.\.\/j-socket" \}$/m, 'and on j-socket for the transport endpoint');
unlike($manifest, qr/^\[dev-dependencies\]/m, 'with no dev dependencies');

my $vpn = read_file("$root/kernel/crates/j-vpn-l3/src/lib.rs");
like($vpn, qr/^#!\[cfg_attr\(not\(test\), no_std\)\]$/m, 'j-vpn-l3 is no_std outside tests');
like($vpn, qr/pub const VPN_TRANSPORT_PORT: u16 = 41820;/, 'the VPN transport port is fixed');
like($vpn, qr/pub const VPN_MTU: usize = 1420;/, 'the inner MTU is 1420');
like($vpn, qr/pub const HEADER_LEN: usize = 36;/, 'the VPN wire header is 36 bytes');
like($vpn, qr/pub const MAGIC: \[u8; 8\] = \*b"JVPNL3\\0\\0";/, 'the wire magic is JVPNL3');
like($vpn, qr/pub const MAX_SEALED: usize = 1440;/, 'sealed payloads are bounded');
like($vpn, qr/pub const MAX_COUNTER_JUMP: u64 = 1 << 20;/, 'a counter jump is bounded like j-vpn');
like($vpn, qr/pub fn peek\(&self, counter: u64\) -> Result<\(\), VpnError>/, 'the replay window peeks without changing state');
like($vpn, qr/pub fn commit\(&mut self, counter: u64\) -> Result<\(\), VpnError>/, 'and commits only after authentication');
like($vpn, qr/peek\(header\.counter\)/, 'tun_deliver peeks before the AEAD open');
like($vpn, qr/crypto\.open\([\s\S]*window\.commit\(header\.counter\)/, 'and commits the window only after crypto.open succeeds');
like($vpn, qr/pub trait PacketCrypto \{/, 'the AEAD is a seam (j-vpn implements it)');
like($vpn, qr/impl PacketCrypto for MockCrypto/, 'with a deterministic mock in the host tests');
like($vpn, qr/pub enum NatRule \{/, 'NAT/DNAT boundary rules exist');
like($vpn, qr/SnatExit,/, 'with an exit-node SNAT rule');
like($vpn, qr/Dnat \{ protocol: u8, port: u16 \},/, 'a DNAT rule');
like($vpn, qr/LanInbound \{ peer: u32 \},/, 'and a per-peer LAN inbound rule');
like($vpn, qr/pub const OP_TUN_READ: u32 = 0x01;/, 'the TUN read capability op exists');
like($vpn, qr/pub const OP_TUN_WRITE: u32 = 0x02;/, 'the TUN write op exists');
like($vpn, qr/pub const OP_KEY_INSTALL: u32 = 0x04;/, 'keys are installed through a capability');
like($vpn, qr/pub const OP_PEER_CONFIG: u32 = 0x08;/, 'and peer/NAT config through a capability');
like($vpn, qr/pub const OP_TRANSPORT: u32 = 0x10;/, 'with the transport endpoint op');
like($vpn, qr/pub fn tun_write\(&mut self, cap: Cap, inner: &\[u8\], crypto: &impl PacketCrypto\)/, 'tun_write injects an inner packet');
like($vpn, qr/pub fn tun_deliver\(&mut self, frame: &\[u8\], crypto: &impl PacketCrypto\)/, 'tun_deliver decrypts one transport frame');
like($vpn, qr/pub fn tun_read\(&mut self, cap: Cap, out: &mut \[u8\]\)/, 'tun_read reads inner packets out');
like($vpn, qr/pub fn transport_recv\(&mut self, cap: Cap, out: &mut \[u8\]\)/, 'transport_recv pulls transport frames');
like($vpn, qr/pub fn configure_interface\(/, 'the L3 interface is configured');
like($vpn, qr/pub fn add_peer\(/, 'peers are added with their prefix route');
like($vpn, qr/pub fn set_exit_node\(/, 'an exit node is selected');
like($vpn, qr/pub fn install_key\(/, 'key slots are installed');
like($vpn, qr/pub fn add_nat_rule\(/, 'and NAT rules added');

my $route = read_file("$root/kernel/crates/j-route/src/lib.rs");
like($route, qr/pub const MAX_PEER_ROUTES: usize = 16;/, 'j-route has a bounded per-peer route table');
like($route, qr/pub struct PeerRoute \{/, 'with a PeerRoute type');
like($route, qr/pub is_exit: bool,/, 'that marks the exit route');
like($route, qr/pub fn add_peer_route\(/, 'add_peer_route installs a peer prefix');
like($route, qr/pub fn set_exit_node\(/, 'set_exit_node installs the exit default route');
like($route, qr/pub fn clear_exit_node\(/, 'clear_exit_node removes it');
like($route, qr/pub fn lookup_peer\(/, 'lookup_peer answers the per-peer route');
like($route, qr/pub fn lookup\(&self, dest: Ipv4Addr\) -> Result<Route, RouteError> \{[\s\S]*lookup_peer\(dest\)/, 'lookup competes peer routes with interface routes');

my $socket = read_file("$root/kernel/crates/j-socket/src/lib.rs");
like($socket, qr/pub const VPN_MAX_DATAGRAMS: usize = 8;/, 'j-socket sizes the VPN ring to 8 datagrams');
like($socket, qr/pub const VPN_MAX_PAYLOAD: usize = 2100;/, 'and each VPN datagram to the full transport frame');
like($socket, qr/pub fn bind_vpn\(/, 'bind_vpn binds the sized endpoint');
like($socket, qr/pub fn deliver_vpn\(/, 'deliver_vpn queues an incoming frame');
like($socket, qr/pub fn recv_vpn\(/, 'recv_vpn reads it under the capability');
like($socket, qr/pub fn send_vpn\(/, 'send_vpn frames a sent datagram');
like($socket, qr/pub fn close_vpn\(/, 'close_vpn closes it');

my $core_manifest = read_file("$root/kernel/crates/j-core/Cargo.toml");
like($core_manifest, qr/^j-vpn-l3 = \{ path = "\.\.\/j-vpn-l3" \}$/m, 'j-core depends on j-vpn-l3');
my $selftest = read_file("$root/kernel/crates/j-core/src/selftest.rs");
my $bridge = read_file("$root/kernel/crates/j-vpn-l3/src/bridge.rs");
like($manifest, qr/^j-vpn = \{ path = "\.\.\/j-vpn" \}$/m, 'j-vpn-l3 depends on the j-vpn protocol crate');
like($vpn, qr/^pub mod bridge;$/m, 'j-vpn-l3 exports the j-vpn CryptoSuite bridge');
like($bridge, qr/pub struct SeamSuite</, 'SeamSuite bridges a PacketCrypto seam to j_vpn::CryptoSuite');
like($bridge, qr/impl<'a, C: PacketCrypto> j_vpn::CryptoSuite for SeamSuite/, 'the seam is exposed as a j_vpn CryptoSuite');
like($bridge, qr/pub struct SuiteCrypto</, 'SuiteCrypto drives the L3 seam over a j_vpn CryptoSuite');
like($bridge, qr/impl<'a, S: j_vpn::CryptoSuite> PacketCrypto for SuiteCrypto/, 'a j_vpn CryptoSuite implements the L3 seam');
like($bridge, qr/j_vpn::cipher_alg_supported/, 'algorithm ids are checked against the crypto profile registry');
like($bridge, qr/accept_authenticated\(/, 'the bridge test drives the j-vpn reference accept flow');
like($bridge, qr/fn j_vpn_reference_flow_accepts_a_frame_sealed_through_the_l3_seam/, 'the reference-flow host test is present');
like($bridge, qr/BRIDGE_MAX_COUNTER_JUMP/, 'the bridge pins the MAX_COUNTER_JUMP reference');
my $vbridge = read_file("$root/kernel/crates/j-core/src/vpn_bridge.rs");
like($vbridge, qr/pub fn deliver_transport\(/, 'j-core bridges transport frames into the L3 interface');
like($vbridge, qr/pub fn write_inner\(/, 'and inner packets out through it');
like($vbridge, qr/VPN_TRANSPORT_PORT/, 'on the VPN transport port');
my $net_service = read_file("$root/kernel/crates/j-core/src/net_service.rs");
like($net_service, qr/pub fn receive_frame_with_crypto\(/, 'the net service receive path takes the VPN crypto seam');
like($net_service, qr/FrameOutcome::Vpn/, 'a VPN transport frame is routed to the L3 interface, not a socket');
like($net_service, qr/pub fn vpn_nic_frame\(/, 'outbound inner packets seal into a NIC frame');
like($net_service, qr/port == j_vpn_l3::VPN_TRANSPORT_PORT as u64/, 'the VPN transport port is reserved from socket binds');
like($selftest, qr/vpn_bridge::open\(/, 'the QEMU selftest opens the kernel VPN bridge');
like($selftest, qr/net_service::receive_frame_with_crypto\(/, 'and drives the net service VPN receive path');
like($selftest, qr/report\.record\("vpn_l3", test_vpn_l3\(\)\)/, 'the vpn_l3 selftest is wired into run_all');
like($selftest, qr/impl j_vpn_l3::PacketCrypto for VpnMockCrypto/, 'with a kernel-side mock of the crypto seam');

my $doc = read_file("$root/docs/j-kernel.md");
like($doc, qr/### Parallel slice — L3 VPN interface \(kernel\)/, 'docs/j-kernel.md records the L3 VPN interface slice');
like($doc, qr/kernel\/crates\/j-vpn-l3/, 'naming the crate');
like($doc, qr/J: selftest vpn_l3 ok/, 'and the QEMU selftest marker');
my $vpn_doc = read_file("$root/docs/home-vpn-engine.md");
like($vpn_doc, qr/kernel\/crates\/j-vpn-l3/, 'docs/home-vpn-engine.md records the built kernel interface');
like($vpn_doc, qr/Key agreement stays in the service/, 'and the handshake/key placement decision');

# --- host tests -------------------------------------------------------------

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

my $cargo = $ENV{'CARGO'} || find_exe('cargo', "$ENV{'HOME'}/.cargo/bin");
my $rustc = $ENV{'RUSTC'} || find_exe('rustc', "$ENV{'HOME'}/.cargo/bin");
my $qemu = $ENV{'QEMU'} || find_exe('qemu-system-x86_64', '/usr/bin');
my $have_target = 0;
if (length $rustc) {
	my $sysroot = `'$rustc' --print sysroot 2>/dev/null`;
	$sysroot =~ s/\s+\z//;
	$have_target = 1 if length $sysroot && -d "$sysroot/lib/rustlib/x86_64-unknown-uefi";
}
my $ovmf = $ENV{'OVMF'} || '';
if (!length $ovmf) {
	for my $path ('/usr/share/ovmf/OVMF.fd', '/usr/share/OVMF/OVMF.fd', '/usr/share/qemu/OVMF.fd') {
		if (-f $path) { $ovmf = $path; last; }
	}
}

SKIP: {
	skip 'no cargo toolchain on this machine', 4 unless length $cargo;
	my $target_dir = tempdir(CLEANUP => 1);
	local $ENV{'CARGO_TARGET_DIR'} = $target_dir;
	local $ENV{'CARGO_BUILD_JOBS'} = 2;
	my $out = `'$cargo' test --offline --manifest-path '$root/kernel/Cargo.toml' -p j-vpn-l3 -p j-route -p j-socket 2>&1`;
	is($? >> 8, 0, 'host tests pass for j-vpn-l3, j-route and j-socket') or diag($out);
	like($out, qr/tests::forged_packets_leave_the_replay_window_unchanged \.\.\. ok/, 'the forged-packet test proves a bad tag moves no window');
	like($out, qr/tests::nat_dnat_boundary_rules_are_enforced_and_counted \.\.\. ok/, 'the NAT/DNAT boundary test ran');
	like($out, qr/tests::peer_routes_and_exit_node_reach_j_route \.\.\. ok/, 'the peer routes and exit node test ran');
}

SKIP: {
	my $why = '';
	$why ||= 'no cargo toolchain on this machine' unless length $cargo;
	$why ||= 'the x86_64-unknown-uefi target is not installed' unless $have_target;
	$why ||= 'qemu-system-x86_64 is not available' unless length $qemu;
	$why ||= 'no OVMF firmware found' unless length $ovmf;
	skip $why, 3 if length $why;
	my $target_dir = tempdir(CLEANUP => 1);
	local $ENV{'CARGO_TARGET_DIR'} = $target_dir;
	local $ENV{'CARGO_BUILD_JOBS'} = 2;
	my $out = `'$^X' '$script' --selftest --timeout 40 2>&1`;
	is($? >> 8, 0, 'the QEMU selftest boot passes') or diag($out);
	like($out, qr/^J: selftest vpn_l3 ok$/m, 'the L3 VPN interface selftest passes');
	unlike($out, qr/^J: selftest \S+ FAIL/m, 'no selftest failed');
}

done_testing();

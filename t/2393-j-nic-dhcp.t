# tests-for: kernel/crates/j-nic/Cargo.toml kernel/crates/j-nic/src/lib.rs kernel/Cargo.toml kernel/Cargo.lock docs/j-kernel.md
# covers:    Slice 8 host-testable Ethernet real-NIC + DHCP groundwork (job
#            00001460): the j-nic driver model — e1000-style register helpers,
#            16-byte RX/TX descriptors and the bounded descriptor ring, the
#            DHCP client (BOOTP/magic/options build and parse, DISCOVER/
#            REQUEST over UDP 68->67 through j-net, OFFER/ACK/NAK, lease),
#            apply_lease into j-route, and MockNic.

use strict;
use warnings;

use Cwd qw(abs_path);
use File::Temp qw(tempdir);
use FindBin;
use Test::More;
use File::Slurp qw(read_file);

my $root = abs_path("$FindBin::Bin/..");

# --- static contract ---------------------------------------------------------

my $manifest = read_file("$root/kernel/crates/j-nic/Cargo.toml");
like($manifest, qr/^name = "j-nic"$/m, 'the j-nic crate exists');
like($manifest, qr/^j-net = \{ path = "\.\.\/j-net" \}$/m, 'j-nic depends on j-net');
like($manifest, qr/^j-route = \{ path = "\.\.\/j-route" \}$/m, 'and on j-route');
my $workspace = read_file("$root/kernel/Cargo.toml");
like($workspace, qr/members = \["crates\/\*"\]/, 'the kernel workspace globs in the new crate');
my $lock = read_file("$root/kernel/Cargo.lock");
like($lock, qr/name = "j-nic"\nversion = "0\.1\.0"/, 'the kernel lock records j-nic');

my $lib = read_file("$root/kernel/crates/j-nic/src/lib.rs");
like($lib, qr/^#!\[cfg_attr\(not\(test\), no_std\)\]$/m, 'j-nic is no_std outside tests');
like($lib, qr/pub const NIC_RCTL: u32 = 0x0100;/, 'the e1000 receive control offset is pinned');
like($lib, qr/pub const NIC_TCTL: u32 = 0x0400;/, 'the transmit control offset is pinned');
like($lib, qr/pub const NIC_RDBAL: u32 = 0x2800;/, 'the RX ring base offset is pinned');
like($lib, qr/pub const NIC_TDBAL: u32 = 0x3800;/, 'the TX ring base offset is pinned');
like($lib, qr/pub const NIC_RAL: u32 = 0x5400;/, 'the MAC address register offset is pinned');
like($lib, qr/pub fn ctrl_enable\(/, 'the CTRL enable value exists');
like($lib, qr/pub fn rctl_enable\(/, 'the RCTL enable value exists');
like($lib, qr/pub fn tctl_enable\(/, 'the TCTL enable value exists');
like($lib, qr/pub fn status_link_up\(/, 'link status is decoded');
like($lib, qr/pub fn mac_registers\(/, 'MAC register packing exists');
like($lib, qr/pub fn parse_mac\(/, 'and parsing back');
like($lib, qr/pub const DESC_SIZE: usize = 16;/, 'the 16-byte legacy descriptor is pinned');
like($lib, qr/pub struct RxDesc \{/, 'the RX descriptor is modelled');
like($lib, qr/pub struct TxDesc \{/, 'the TX descriptor is modelled');
like($lib, qr/pub fn ring_length_bytes\(/, 'the ring length validation exists');
like($lib, qr/pub struct DescRing \{/, 'the bounded descriptor ring exists');
like($lib, qr/pub fn push\(/, 'ring pushes are bounded');
like($lib, qr/pub fn complete\(/, 'and completions advance the head');
like($lib, qr/pub const DHCP_CLIENT_PORT: u16 = 68;/, 'DHCP client port 68 is pinned');
like($lib, qr/pub const DHCP_SERVER_PORT: u16 = 67;/, 'DHCP server port 67 is pinned');
like($lib, qr/pub const DHCP_MAGIC: \[u8; 4\] = \[0x63, 0x82, 0x53, 0x63\];/, 'the DHCP magic cookie is pinned');
like($lib, qr/pub fn build_dhcp_packet\(/, 'DHCP client messages are built');
like($lib, qr/pub fn build_dhcp_reply\(/, 'DHCP replies are built');
like($lib, qr/pub fn parse_dhcp_packet\(/, 'DHCP replies are parsed');
like($lib, qr/pub fn parse_dhcp_request\(/, 'DHCP requests are parsed');
like($lib, qr/pub struct DhcpClient \{/, 'the DHCP client state machine exists');
like($lib, qr/pub enum DhcpState \{/, 'the DHCP states are named');
like($lib, qr/pub fn acquire</, 'the client acquires a lease');
like($lib, qr/pub struct DhcpLease \{/, 'the lease is modelled');
like($lib, qr/pub fn prefix_from_mask\(/, 'the mask prefix conversion exists');
like($lib, qr/pub fn apply_lease\(/, 'the lease applies to the route table');
like($lib, qr/pub trait NicTransport \{/, 'the transport seam exists');
like($lib, qr/pub struct MockNic \{/, 'the mock NIC exists');
like($lib, qr/build_udp_frame\(/, 'the DHCP framing uses j-net build_udp_frame');
like($lib, qr/parse_udp_frame\(/, 'and parses frames with j-net parse_udp_frame');
like($lib, qr/table\.add_interface\(/, 'the lease adds a j-route interface');
like($lib, qr/table\.set_gateway\(/, 'and sets the gateway');
like($lib, qr/fn register_offsets_and_enable_values/, 'the register host test is present');
like($lib, qr/fn descriptor_ring_and_descriptors/, 'the ring/descriptor host test is present');
like($lib, qr/fn dhcp_packet_builds_discover_and_request_and_parses_reply/, 'the DHCP build/parse host test is present');
like($lib, qr/fn dhcp_parse_refuses_malformed_packets/, 'the malformed DHCP host test is present');
like($lib, qr/fn mock_nic_frames_offer_and_ack_over_udp/, 'the MockNic exchange host test is present');
like($lib, qr/fn dhcp_acquire_handles_leases_link_down_silence_and_nak/, 'the acquire/refusal host test is present');
like($lib, qr/fn apply_lease_sets_route_interface_and_gateway/, 'the route apply host test is present');
like($lib, qr/fn prefix_from_mask_handles_edges/, 'the prefix mask host test is present');

my $doc = read_file("$root/docs/j-kernel.md");
like($doc, qr/kernel\/crates\/j-nic/, 'the docs name the real-NIC + DHCP model');
like($doc, qr/Ethernet real-NIC \+ DHCP model \(job 00001460\)/, 'the Slice 8 status records the host-testable NIC/DHCP model built');
like($doc, qr/t\/2393-j-nic-dhcp\.t/, 'and the NIC/DHCP test is named');
like($doc, qr/ks5 VM 104/, 'the kernel VM runs stay on ks5 VM 104');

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

SKIP: {
	skip 'no cargo toolchain on this machine', 5 unless length $cargo;
	my $target_dir = tempdir(CLEANUP => 1);
	local $ENV{'CARGO_TARGET_DIR'} = $target_dir;
	local $ENV{'CARGO_BUILD_JOBS'} = 2;
	my $out = `'$cargo' test --offline --manifest-path '$root/kernel/Cargo.toml' -p j-nic 2>&1`;
	is($? >> 8, 0, 'host tests pass for j-nic') or diag($out);
	like($out, qr/test result: ok\. 8 passed; 0 failed/, 'the j-nic host tests ran');
	like($out, qr/tests::mock_nic_frames_offer_and_ack_over_udp \.\.\. ok/, 'the NIC DHCP exchange test ran');
	like($out, qr/tests::apply_lease_sets_route_interface_and_gateway \.\.\. ok/, 'the route apply test ran');
	like($out, qr/tests::descriptor_ring_and_descriptors \.\.\. ok/, 'the descriptor ring test ran');
}

done_testing();

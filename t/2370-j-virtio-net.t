#!/usr/bin/env perl
# tests-for: kernel/Cargo.toml kernel/Cargo.lock kernel/crates/j-virtio-net/Cargo.toml kernel/crates/j-virtio-net/src/lib.rs docs/j-kernel.md
# covers:    J parallel slice 4d: the host-testable, no_std, allocation-free
#            virtio-net protocol crate j-virtio-net (modern 12-byte and legacy
#            10-byte header codec with refusals, UDP csum offset helper inside
#            an Ethernet+IPv4+UDP frame, control virtqueue MAC/RX commands and
#            feature validation/negotiation).

use strict;
use warnings;

use Cwd qw(abs_path);
use File::Temp qw(tempdir);
use FindBin;
use lib "$FindBin::Bin/lib", "t/lib";
use Test::More;
use File::Slurp qw(read_file);

my $root = abs_path("$FindBin::Bin/..");
my $manifest = "$root/kernel/Cargo.toml";
like(read_file($manifest), qr/"crates\/(?:j-virtio-net|\*)"/, 'j-virtio-net is covered by the kernel workspace members');
my $crate_manifest = read_file("$root/kernel/crates/j-virtio-net/Cargo.toml");
like($crate_manifest, qr/^name = "j-virtio-net"$/m, 'j-virtio-net manifest names j-virtio-net');
unlike($crate_manifest, qr/^\[dependencies\]/m, 'j-virtio-net has no dependencies');
my $lock = read_file("$root/kernel/Cargo.lock");
like($lock, qr/name = "j-virtio-net"\nversion = "0\.1\.0"/, 'the kernel lock records j-virtio-net');
my $lib = read_file("$root/kernel/crates/j-virtio-net/src/lib.rs");
like($lib, qr/#!\[cfg_attr\(not\(test\), no_std\)\]/, 'j-virtio-net is no_std outside tests');
like($lib, qr/pub const MODERN_HEADER_LEN: usize = 12;/, 'the modern header is 12 bytes');
like($lib, qr/pub const LEGACY_HEADER_LEN: usize = 10;/, 'the legacy header is 10 bytes');
like($lib, qr/pub const FLAG_NEEDS_CSUM: u8 = 0x01;/, 'the NEEDS_CSUM flag bit is defined');
like($lib, qr/pub const FLAG_HOST_CSUM: u8 = 0x02;/, 'the HOST_CSUM flag bit is defined');
like($lib, qr/pub const FLAG_GSO: u8 = 0x10;/, 'the GSO flag bit is defined');
like($lib, qr/pub const FLAG_GSO_UDP: u8 = 0x20;/, 'the GSO_UDP flag bit is defined');
like($lib, qr/pub const FLAG_MASK: u8 =/, 'the known flag mask is defined');
like($lib, qr/pub const GSO_NONE: u8 = 0;/, 'GSO_NONE is defined');
like($lib, qr/pub const GSO_TCPV4: u8 = 1;/, 'GSO_TCPV4 is defined');
like($lib, qr/pub const GSO_UDP: u8 = 3;/, 'GSO_UDP is defined');
like($lib, qr/pub const GSO_TCPV6: u8 = 4;/, 'GSO_TCPV6 is defined');
like($lib, qr/pub const GSO_ECN: u8 = 0x80;/, 'the GSO ECN bit is defined');
like($lib, qr/pub const CTRL_MAC_ADDR_SET: u8 = 0x01;/, 'the MAC_ADDR_SET command is defined');
like($lib, qr/pub const CTRL_RX_NOUNI: u8 = 0x05;/, 'the RX NOUNI command is defined');
like($lib, qr/pub const VIRTIO_NET_F_MAC: u64 = 1 << 5;/, 'the MAC feature bit is defined');
like($lib, qr/pub const VIRTIO_NET_F_CTRL_VQ: u64 = 1 << 17;/, 'the CTRL_VQ feature bit is defined');
like($lib, qr/pub const SUPPORTED_FEATURES: u64 =/, 'the supported feature subset is defined');
like($lib, qr/pub enum VirtioNetError/, 'the error type is bounded');
for my $variant (qw(Truncated BadFlags BadGsoType BadGsoSize BadHeaderLen HeaderTooLong CsumOutOfRange BadMac UnknownCtrlClass UnknownCtrlCommand BadCtrlLength BadCtrlValue NotIpv4 BadIhl NotUdp UnsupportedFeature FeatureNotOffered)) {
	like($lib, qr/^\t${variant},$/m, "VirtioNetError has $variant");
}
like($lib, qr/pub struct VirtioNetHeader \{/, 'the header record exists');
like($lib, qr/pub fn encode_modern\(/, 'encode_modern is exported');
like($lib, qr/pub fn decode_modern\(/, 'decode_modern is exported');
like($lib, qr/pub fn encode_legacy\(/, 'encode_legacy is exported');
like($lib, qr/pub fn decode_legacy\(/, 'decode_legacy is exported');
like($lib, qr/pub fn validate_header\(/, 'validate_header is exported');
like($lib, qr/pub fn udp_checksum_offsets\(/, 'udp_checksum_offsets is exported');
like($lib, qr/pub fn udp_payload\(/, 'udp_payload is exported');
like($lib, qr/pub fn udp_offload_header\(/, 'udp_offload_header is exported');
like($lib, qr/pub enum CtrlCommand \{/, 'the control command type exists');
like($lib, qr/pub fn encode_ctrl_mac_set\(/, 'encode_ctrl_mac_set is exported');
like($lib, qr/pub fn encode_ctrl_rx\(/, 'encode_ctrl_rx is exported');
like($lib, qr/pub fn decode_ctrl_command\(/, 'decode_ctrl_command is exported');
like($lib, qr/pub fn validate_features\(/, 'validate_features is exported');
like($lib, qr/pub fn negotiate_features\(/, 'negotiate_features is exported');
my ($prod) = split(/^#\[cfg\(test\)\]/m, $lib, 2);
unlike($prod, qr/\b(?:Vec|Box|String|alloc::)/, 'the parser itself never allocates (tests may use Vec)');
like($lib, qr/fn modern_header_round_trip_and_validate/, 'the modern header round-trip test is present');
like($lib, qr/fn legacy_header_round_trip_and_validate/, 'and the legacy header round-trip test');
like($lib, qr/fn header_refusals/, 'and the header refusal test');
like($lib, qr/fn csum_offsets_outside_the_frame_are_refused/, 'and the csum-out-of-frame test');
like($lib, qr/fn udp_csum_offsets_inside_eth_ipv4_udp_frame/, 'and the UDP offsets test');
like($lib, qr/fn udp_helper_refusals/, 'and the UDP helper refusal test');
like($lib, qr/fn control_mac_set_round_trip_and_refusals/, 'and the control MAC set test');
like($lib, qr/fn control_rx_mode_round_trip_and_refusals/, 'and the control RX mode test');
like($lib, qr/fn feature_validation_and_negotiation/, 'and the feature negotiation test');
my $doc = read_file("$root/docs/j-kernel.md");
like($doc, qr/Parallel slice.*Virtio-net header and control-queue protocol crate \(4d\)/s, 'the roadmap carries the 4d slice');
like($doc, qr/Parallel slice.*Virtio-net header and control-queue protocol crate \(4d\).*built/s, 'the roadmap records the 4d crate built');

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
	skip 'no cargo toolchain on this machine', 4 unless length $cargo;
	my $target_dir = tempdir(CLEANUP => 1);
	local $ENV{'CARGO_TARGET_DIR'} = $target_dir;
	local $ENV{'CARGO_BUILD_JOBS'} = 2;
	my $out = `'$cargo' test --offline --manifest-path '$manifest' -p j-virtio-net 2>&1`;
	is($? >> 8, 0, 'cargo test -p j-virtio-net passes') or diag($out);
	like($out, qr/test result: ok\. 9 passed; 0 failed/, 'the j-virtio-net tests ran');
	like($out, qr/modern_header_round_trip_and_validate/, 'the modern header round trip is covered');
	like($out, qr/feature_validation_and_negotiation/, 'and the feature negotiation');
}

done_testing();

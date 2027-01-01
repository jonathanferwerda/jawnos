#!/usr/bin/env perl
# tests-for: kernel/Cargo.toml kernel/Cargo.lock kernel/crates/j-route/Cargo.toml kernel/crates/j-route/src/lib.rs docs/j-kernel.md
# covers:    J parallel slice 4c: the host-testable, no_std, allocation-free
#            routing helpers in j-route (ARP packet + Ethernet header codec with
#            malformed refusals, bounded ARP cache with insert/lookup/touch/
#            expiry/pending requests/full refusal, bounded IPv4 route table
#            with longest-prefix on-link and gateway lookup, NoRoute and
#            invalid-prefix refusals).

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
like(read_file($manifest), qr/"crates\/(?:j-route|\*)"/, 'j-route is covered by the kernel workspace members');
my $crate_manifest = read_file("$root/kernel/crates/j-route/Cargo.toml");
like($crate_manifest, qr/^name = "j-route"$/m, 'j-route manifest names j-route');
unlike($crate_manifest, qr/^\[dependencies\]/m, 'j-route has no dependencies');
my $lock = read_file("$root/kernel/Cargo.lock");
like($lock, qr/name = "j-route"\nversion = "0\.1\.0"/, 'the kernel lock records j-route');
my $lib = read_file("$root/kernel/crates/j-route/src/lib.rs");
like($lib, qr/#!\[cfg_attr\(not\(test\), no_std\)\]/, 'j-route is no_std outside tests');
like($lib, qr/pub const ETH_HEADER_LEN: usize = 14;/, 'the Ethernet header is 14 bytes');
like($lib, qr/pub const ARP_PACKET_LEN: usize = 28;/, 'the ARP packet is 28 bytes');
like($lib, qr/pub const ETHERTYPE_ARP: u16 = 0x0806;/, 'the ARP ethertype is 0x0806');
like($lib, qr/pub const ARP_HTYPE_ETHERNET: u16 = 1;/, 'the ARP hardware type is Ethernet');
like($lib, qr/pub const ARP_PTYPE_IPV4: u16 = 0x0800;/, 'the ARP protocol type is IPv4');
like($lib, qr/pub const MAX_ENTRIES: usize = 64;/, 'the ARP cache is bounded at 64 entries');
like($lib, qr/pub const MAX_PENDING: usize = 64;/, 'the pending list is bounded');
like($lib, qr/pub const MAX_INTERFACES: usize = 8;/, 'the route table interfaces are bounded');
like($lib, qr/pub enum RouteError/, 'the error type is bounded');
for my $variant (qw(Truncated WrongType UnsupportedOp BadLength ZeroSender InvalidAddress InvalidPrefix Full NoInterface NoRoute)) {
	like($lib, qr/^\t${variant},$/m, "RouteError has $variant");
}
like($lib, qr/pub struct MacAddr \{/, 'the MAC address type exists');
like($lib, qr/pub struct Ipv4Addr \{/, 'the IPv4 address type exists');
like($lib, qr/pub struct ArpPacket \{/, 'the ARP packet record exists');
like($lib, qr/pub fn encode_arp\(/, 'encode_arp is exported');
like($lib, qr/pub fn decode_arp\(/, 'decode_arp is exported');
like($lib, qr/pub fn encode_eth_header\(/, 'encode_eth_header is exported');
like($lib, qr/pub fn parse_eth_header\(/, 'parse_eth_header is exported');
like($lib, qr/pub fn build_arp_frame\(/, 'build_arp_frame is exported');
like($lib, qr/pub fn parse_arp_frame\(/, 'parse_arp_frame is exported');
like($lib, qr/pub struct ArpCache \{/, 'the ARP cache exists');
like($lib, qr/pub fn insert\(&mut self, ip: Ipv4Addr, mac: MacAddr, now_ms: u64\)/, 'cache insert exists');
like($lib, qr/pub fn lookup\(&mut self, ip: Ipv4Addr, now_ms: u64\)/, 'cache lookup exists');
like($lib, qr/pub fn touch\(&mut self, ip: Ipv4Addr, now_ms: u64\)/, 'cache touch exists');
like($lib, qr/pub fn expire\(&mut self, now_ms: u64\)/, 'cache expire exists');
like($lib, qr/pub fn pending_add\(/, 'the pending request API exists');
like($lib, qr/pub fn pending_remove\(/, 'the pending request removal exists');
like($lib, qr/pub struct RouteTable \{/, 'the route table exists');
like($lib, qr/pub fn add_interface\(/, 'add_interface is exported');
like($lib, qr/pub fn set_gateway\(/, 'set_gateway is exported');
like($lib, qr/pub fn lookup\(&self, dest: Ipv4Addr\) -> Result<Route, RouteError>/, 'the route lookup is exported');
like($lib, qr/pub fn arp_target\(&self\)/, 'the route ARP target exists');
my ($prod) = split(/^#\[cfg\(test\)\]/m, $lib, 2);
unlike($prod, qr/\b(?:Vec|Box|String|alloc::)/, 'the parser itself never allocates (tests may use Vec)');
like($lib, qr/fn arp_request_and_reply_round_trip/, 'the ARP round-trip test is present');
like($lib, qr/fn malformed_arp_packets_are_refused/, 'and the malformed ARP refusal test');
like($lib, qr/fn ethernet_header_and_arp_frame_round_trip/, 'and the Ethernet/ARP frame test');
like($lib, qr/fn arp_cache_insert_lookup_touch_and_expiry/, 'and the cache lifetime test');
like($lib, qr/fn arp_cache_full_table_and_pending_list/, 'and the full-table/pending-list test');
like($lib, qr/fn route_longest_prefix_match_on_link_and_gateway/, 'and the route longest-prefix test');
like($lib, qr/fn route_refuses_invalid_prefix_zero_interfaces_and_missing_gateway_interface/, 'and the route refusal test');
my $doc = read_file("$root/docs/j-kernel.md");
like($doc, qr/Parallel slice.*ARP cache and IPv4 route.*\(4c\)/s, 'the roadmap carries the 4c slice');
like($doc, qr/Parallel slice.*ARP cache and IPv4 route.*\(4c\).*built/s, 'the roadmap records the 4c crate built');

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
	my $out = `'$cargo' test --offline --manifest-path '$manifest' -p j-route 2>&1`;
	is($? >> 8, 0, 'cargo test -p j-route passes') or diag($out);
	like($out, qr/test result: ok\. 7 passed; 0 failed/, 'the j-route tests ran');
	like($out, qr/arp_request_and_reply_round_trip/, 'the ARP round trip is covered');
	like($out, qr/route_longest_prefix_match_on_link_and_gateway/, 'and the route longest-prefix match');
}

done_testing();

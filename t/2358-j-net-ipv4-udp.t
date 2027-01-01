# tests-for: kernel/Cargo.toml kernel/Cargo.lock kernel/crates/j-net/Cargo.toml kernel/crates/j-net/src/lib.rs docs/j-kernel.md
# covers:    J parallel slice 4a: the host-testable, no_std, allocation-free
#            Ethernet/IPv4/UDP packet codec in j-net (parse and build, IPv4
#            header checksum and UDP pseudo-header checksum, fragment/bad-IHL/
#            truncation/malformed-UDP-length refusal, bounds checks).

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
like(read_file($manifest), qr/"crates\/(?:j-net|\*)"/, 'j-net is covered by the kernel workspace members');
my $crate_manifest = read_file("$root/kernel/crates/j-net/Cargo.toml");
like($crate_manifest, qr/^name = "j-net"$/m, 'j-net manifest names j-net');
unlike($crate_manifest, qr/^\[dependencies\]/m, 'j-net has no dependencies');
my $lock = read_file("$root/kernel/Cargo.lock");
like($lock, qr/name = "j-net"\nversion = "0\.1\.0"/, 'the kernel lock records j-net');
my $lib = read_file("$root/kernel/crates/j-net/src/lib.rs");
like($lib, qr/#!\[cfg_attr\(not\(test\), no_std\)\]/, 'j-net is no_std outside tests');
like($lib, qr/pub const ETH_HEADER_LEN: usize = 14;/, 'the Ethernet header is 14 bytes');
like($lib, qr/pub const ETHERTYPE_IPV4: u16 = 0x0800;/, 'the IPv4 ethertype is 0x0800');
like($lib, qr/pub const IP_PROTO_UDP: u8 = 17;/, 'UDP protocol number is 17');
like($lib, qr/pub enum NetError/, 'the error type is bounded');
for my $variant (qw(TooSmall NotEthernet NotIPv4 BadIhl Truncated BadChecksum Fragmented BadUdpLength NotUdp TooLarge)) {
	like($lib, qr/^\t${variant},$/m, "NetError has $variant");
}
like($lib, qr/pub fn checksum16\(/, 'checksum16 is exported');
like($lib, qr/pub fn parse_ethernet\(/, 'parse_ethernet is exported');
like($lib, qr/pub fn parse_ipv4\(/, 'parse_ipv4 is exported');
like($lib, qr/pub fn parse_udp\(/, 'parse_udp is exported');
like($lib, qr/pub fn parse_udp_frame\(/, 'parse_udp_frame is exported');
like($lib, qr/pub fn write_ethernet\(/, 'write_ethernet is exported');
like($lib, qr/pub fn write_ipv4\(/, 'write_ipv4 is exported');
like($lib, qr/pub fn write_udp\(/, 'write_udp is exported');
like($lib, qr/pub fn build_udp_frame\(/, 'build_udp_frame is exported');
unlike($lib, qr/\b(?:Vec|Box|String|alloc::)/, 'the codec never allocates');
like($lib, qr/fn round_trip_build_then_parse/, 'the build->parse round-trip test is present');
like($lib, qr/fn checksums_verify_and_corruption_is_refused/, 'and the checksum corruption refusal test');
like($lib, qr/fn truncation_is_refused/, 'and the truncation test');
like($lib, qr/fn fragments_are_refused/, 'and the fragment refusal test');
like($lib, qr/fn malformed_udp_lengths_are_refused/, 'and the malformed UDP length test');
like($lib, qr/fn builder_bounds_and_oversize_are_refused/, 'and the builder bounds test');
my $doc = read_file("$root/docs/j-kernel.md");
like($doc, qr/Parallel slice.*Minimal IPv4\/UDP packet codec \(4a\)/s, 'the roadmap carries the 4a slice');
like($doc, qr/Parallel slice.*Minimal IPv4\/UDP packet codec \(4a\).*built/s, 'the roadmap records the 4a codec built');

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
	my $out = `'$cargo' test --offline --manifest-path '$manifest' -p j-net 2>&1`;
	is($? >> 8, 0, 'cargo test -p j-net passes') or diag($out);
	like($out, qr/test result: ok\. 13 passed; 0 failed/, 'the j-net tests ran');
	like($out, qr/checksums_verify_and_corruption_is_refused/, 'checksum verification is covered');
	like($out, qr/fragments_are_refused/, 'and fragment refusal');
}

done_testing();

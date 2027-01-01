# tests-for: kernel/Cargo.toml kernel/Cargo.lock kernel/crates/j-vpn/Cargo.toml kernel/crates/j-vpn/src/lib.rs docs/home-vpn-engine.md
# covers:    the j-vpn protocol framing crate (job 00001316, docs/home-vpn-engine.md):
#            no_std, no-dependency, allocation-free data and 1-RTT handshake
#            headers, replay window, capability grants and the crypto trait
#            seams, with the host tests passing under cargo test -p j-vpn.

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
like(read_file($manifest), qr/"crates\/(?:j-vpn|\*)"/, 'j-vpn is covered by the kernel workspace members');
my $crate_manifest = read_file("$root/kernel/crates/j-vpn/Cargo.toml");
like($crate_manifest, qr/^name = "j-vpn"$/m, 'j-vpn manifest names j-vpn');
unlike($crate_manifest, qr/^\[dependencies\]/m, 'j-vpn has no dependencies');
my $lock = read_file("$root/kernel/Cargo.lock");
like($lock, qr/name = "j-vpn"\nversion = "0\.1\.0"/, 'the kernel lock records j-vpn');
my $lib = read_file("$root/kernel/crates/j-vpn/src/lib.rs");
like($lib, qr/#!\[cfg_attr\(not\(test\), no_std\)\]/, 'j-vpn is no_std outside tests');
like($lib, qr/pub const MAGIC: \[u8; 8\] = \*b"JVPN0001";/, 'the packet magic names the protocol and framing');
like($lib, qr/pub const VERSION: u8 = 1;/, 'the framing version is 1');
like($lib, qr/pub const ALG_AES256_GCM: u8 = 1;/, 'cipher suite 1 is AES-256-GCM');
like($lib, qr/pub const ALG_CHACHA20_POLY1305: u8 = 2;/, 'cipher suite 2 is ChaCha20-Poly1305');
like($lib, qr/pub const ALG_X25519_MLKEM768: u16 = 1;/, 'the hybrid key agreement id is pinned');
like($lib, qr/pub enum VpnError/, 'the error type is bounded');
for my $variant (qw(TooSmall BadMagic BadVersion BadAlg Truncated Oversize BadChecksum Replay StaleEpoch CapabilityDenied UnknownPeer BadPrefix Full)) {
	like($lib, qr/^\t${variant},$/m, "VpnError has $variant");
}
like($lib, qr/pub fn checksum32\(/, 'checksum32 is exported');
like($lib, qr/pub fn build_data_packet\(/, 'build_data_packet is exported');
like($lib, qr/pub fn parse_data_packet\(/, 'parse_data_packet is exported');
like($lib, qr/pub fn build_handshake_packet\(/, 'build_handshake_packet is exported');
like($lib, qr/pub fn parse_handshake_packet\(/, 'parse_handshake_packet is exported');
like($lib, qr/pub trait CryptoSuite/, 'the AEAD seam is a trait');
like($lib, qr/pub trait HandshakeSuite/, 'the handshake seam is a trait');
like($lib, qr/pub struct ReplayWindow/, 'the replay window is exported');
like($lib, qr/pub struct PeerGrant/, 'the capability grant is exported');
like($lib, qr/pub struct PeerTable/, 'the peer table is exported');
like($lib, qr/pub fn accept_authenticated/, 'the authenticated accept path is exported');
like($lib, qr/pub fn peek\(&self, counter: u64, epoch: u32\)/, 'the two-phase replay peek is exported');
like($lib, qr/pub fn commit\(&mut self, counter: u64, epoch: u32\)/, 'the two-phase replay commit is exported');
like($lib, qr/EpochJump/, 'an epoch jump is a named refusal');
like($lib, qr/Algorithm id namespaces/, 'the algorithm id namespace is documented on the crate');
like($lib, qr/house_key_wrap/, 'the crate names the registry whose ids it maps onto');

# The algorithm ids are pinned to the house crypto profile registry rows.
my $subs = read_file("$root/perl/subroutines.pl");
like($subs, qr/use => 'house_key_wrap', id => 3, primitive => 'X25519 \+ ML-KEM-768'/, 'crypto profile row 3 is the hybrid X25519 + ML-KEM-768 key wrap');
like($subs, qr/use => 'peer_signature', id => 'ed25519'/, 'the peer_signature registry row names ed25519');
like($subs, qr/use => 'peer_signature', id => 'ed25519\+ml-dsa-65'/, 'and the hybrid peer signature row');
like($lib, qr/pub const ALG_X25519_MLKEM768: u16 = 1;/, 'the crate KEM id is its own field id for that hybrid row');

# The crate implements no cryptography: no cipher or KDF crate is named in it.
unlike($lib, qr/\baes_gcm\b|\bchacha20poly1305\b|\bsha2\b|\bhkdf\b|ml_kem|mlkem::/, 'the crate names no crypto primitive of its own');
like($lib, qr/The header is the AAD|header is the AAD/, 'the AAD rule is documented so a downgrade fails the tag check');

my $doc = read_file("$root/docs/home-vpn-engine.md");
like($doc, qr/^# House VPN engine/, 'the design note is the single home for the engine');
like($doc, qr/kernel\/crates\/j-vpn/, 'the design note names the j-vpn crate');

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
	my $out = `'$cargo' test --offline --manifest-path '$manifest' -p j-vpn 2>&1`;
	is($? >> 8, 0, 'cargo test -p j-vpn passes') or diag($out);
	like($out, qr/test result: ok\. 22 passed; 0 failed/, 'the j-vpn tests ran');
	like($out, qr/forged_frame_changes_nothing/, 'a forged frame changing nothing is covered');
	like($out, qr/data_packet_round_trip/, 'the data packet round trip is covered');
	like($out, qr/replay_window_accepts_once_and_refuses_replay/, 'and replay refusal');
}

done_testing();

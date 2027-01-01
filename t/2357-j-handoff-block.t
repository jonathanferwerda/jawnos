#!/usr/bin/perl
# tests-for: kernel/Cargo.toml kernel/Cargo.lock kernel/crates/j-handoff/Cargo.toml kernel/crates/j-handoff/src/lib.rs docs/j-kernel.md
# covers:    J kernel hot reload H2a: the j-handoff block format (fixed header
#            with build id, state-layout ABI, state-partition descriptor and
#            console/build fields; memory-map entries; FNV-1a header checksum;
#            bounds checks and compatibility detection) and its host tests.

use strict;
use warnings;

use Cwd qw(abs_path);
use File::Temp qw(tempdir);
use FindBin;
use Test::More;
use File::Slurp qw(read_file);

my $root = abs_path("$FindBin::Bin/..");
my $manifest = "$root/kernel/Cargo.toml";
my $workspace = read_file($manifest);
like($workspace, qr/members\s*=\s*\[\s*"crates\/\*"\s*\]/, 'j-handoff joins the kernel workspace under the crates/* glob');

my $crate_manifest = read_file("$root/kernel/crates/j-handoff/Cargo.toml");
like($crate_manifest, qr/^name = "j-handoff"$/m, 'j-handoff manifest names j-handoff');
unlike($crate_manifest, qr/^\[dependencies\]/m, 'j-handoff has no dependencies');

my $lib = read_file("$root/kernel/crates/j-handoff/src/lib.rs");
like($lib, qr/#!\[cfg_attr\(not\(test\), no_std\)\]/, 'j-handoff is no_std outside tests');
like($lib, qr/MAGIC: \[u8; 8\] = \*b"JHANDOF1"/, 'the handoff block magic is JHANDOF1');
like($lib, qr/pub const FORMAT_VERSION: u32 = 1;/, 'the format version is 1');
like($lib, qr/pub const FIXED_HEADER_SIZE: usize = 128;/, 'the fixed header is 128 bytes');
like($lib, qr/pub const ENTRY_SIZE: usize = 32;/, 'a memory-map entry is 32 bytes');
like($lib, qr/pub const MAX_ENTRIES: usize = 64;/, 'at most 64 memory-map entries');
like($lib, qr/pub const MAX_BUILD_TAG: usize = 32;/, 'the build tag is 32 bytes');
like($lib, qr/pub const MAX_PHYS_ADDR: u64 = 1 << 52;/, 'entries stay under the 52-bit physical bound');
like($lib, qr/pub enum HandoffError/, 'a bounded error enum is exported');
like($lib, qr/pub struct StateDescriptor/, 'the state-partition descriptor is exported');
like($lib, qr/pub struct MemMapEntry/, 'memory-map entries are exported');
like($lib, qr/pub struct HandoffBlock/, 'the handoff block header is exported');
like($lib, qr/pub fn checksum32\(/, 'the FNV-1a checksum is exported');
like($lib, qr/pub fn encoded_len\(/, 'the encoded length helper is exported');
like($lib, qr/pub fn encode\(/, 'block encoding is exported');
like($lib, qr/pub fn decode\(/, 'block decoding is exported');
like($lib, qr/pub fn entry\(/, 'entry decoding is exported');
like($lib, qr/pub fn check_compatibility\(/, 'build-id/ABI compatibility checking is exported');
like($lib, qr/pub fn is_compatible\(/, 'a boolean compatibility helper is exported');
like($lib, qr/OFF_HEADER_CHECKSUM/, 'the header checksum offset is named');
like($lib, qr/OFF_STATE_SLOT: usize = 32;/, 'the state descriptor slot is in the header');
like($lib, qr/OFF_STATE_BLOCK_COUNT: usize = 36;/, 'the state block count is in the header');
like($lib, qr/OFF_STATE_JOURNAL_ID: usize = 44;/, 'the state journal id is in the header');
like($lib, qr/OFF_CONSOLE_KIND: usize = 33;/, 'the console kind is in the header');
like($lib, qr/OFF_BUILD_TAG: usize = 64;/, 'the build tag is in the header');
like($lib, qr/fn round_trip_header_entries_and_compatibility/, 'a crate test pins the round trip and compatibility');
like($lib, qr/fn buffer_too_small_is_refused/, 'a crate test pins buffer-too-small refusal');
like($lib, qr/fn entry_bounds_and_overflow_are_refused/, 'a crate test pins entry bounds and overflow refusal');
like($lib, qr/fn bad_magic_version_checksum_and_length_are_refused/, 'a crate test pins bad magic/version/checksum/length refusal');
like($lib, qr/fn build_id_and_abi_mismatch_are_detected/, 'a crate test pins build-id/ABI mismatch detection');
like($lib, qr/fn bad_slot_console_tag_and_kind_are_refused/, 'a crate test pins bad slot/console/tag/kind refusal');

my $doc = read_file("$root/docs/j-kernel.md");
like($doc, qr/<a id="hot-reload-h2a"><\/a>/, 'the H2a anchor is present under the hot-reload section');
like($doc, qr/Hot reload H2a.*Handoff block format/s, 'the H2a heading is present');
like($doc, qr/Hot reload H2a.*built 2026-12-31/s, 'H2a is recorded built');
like($doc, qr/JHANDOF1/, 'the design docs name the handoff block magic');
like($doc, qr/state-layout ABI/, 'the design docs name the state-layout ABI');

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
	skip 'no cargo toolchain on this machine', 8 unless length $cargo;
	my $target_dir = tempdir(CLEANUP => 1);
	local $ENV{'CARGO_TARGET_DIR'} = $target_dir;
	local $ENV{'CARGO_BUILD_JOBS'} = 2;
	my $out = `'$cargo' test --offline --manifest-path '$manifest' -p j-handoff 2>&1`;
	is($? >> 8, 0, 'cargo test -p j-handoff passes') or diag($out);
	like($out, qr/test result: ok\. 6 passed; 0 failed/, 'the six j-handoff tests passed');
	like($out, qr/round_trip_header_entries_and_compatibility/, 'the round-trip test ran');
	like($out, qr/buffer_too_small_is_refused/, 'the buffer-too-small test ran');
	like($out, qr/entry_bounds_and_overflow_are_refused/, 'the entry bounds/overflow test ran');
	like($out, qr/bad_magic_version_checksum_and_length_are_refused/, 'the bad header refusal test ran');
	like($out, qr/build_id_and_abi_mismatch_are_detected/, 'the build-id/ABI mismatch test ran');
	like($out, qr/bad_slot_console_tag_and_kind_are_refused/, 'the bad slot/console/tag/kind test ran');
}

done_testing();

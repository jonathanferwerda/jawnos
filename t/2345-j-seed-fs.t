# tests-for: kernel/Cargo.toml kernel/Cargo.lock kernel/crates/j-block/Cargo.toml kernel/crates/j-block/src/lib.rs kernel/crates/j-fs/Cargo.toml kernel/crates/j-fs/src/lib.rs docs/j-kernel.md
# covers:    J parallel slice 2a: the block-device seam (j-block) and the
#            JSEEDIMG v1 read-only seed filesystem (j-fs) build and pass their
#            host tests: round trip, bounds, checksum and refusal cases.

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
my $workspace = read_file($manifest);
like($workspace, qr/members\s*=\s*\[\s*"crates\/\*"\s*\]/, 'the kernel workspace uses the crates/* member glob');
ok(-f "$root/kernel/crates/j-block/Cargo.toml" && -f "$root/kernel/crates/j-fs/Cargo.toml",
	'j-block and j-fs are workspace crates under the glob');

my $block_manifest = read_file("$root/kernel/crates/j-block/Cargo.toml");
like($block_manifest, qr/^name = "j-block"$/m, 'j-block manifest names j-block');
unlike($block_manifest, qr/^\[dependencies\]/m, 'j-block has no dependencies');
my $fs_manifest = read_file("$root/kernel/crates/j-fs/Cargo.toml");
like($fs_manifest, qr/^name = "j-fs"$/m, 'j-fs manifest names j-fs');
like($fs_manifest, qr/j-block = \{ path = "\.\.\/j-block" \}/, 'j-fs builds on the j-block seam');

my $block = read_file("$root/kernel/crates/j-block/src/lib.rs");
like($block, qr/#!\[cfg_attr\(not\(test\), no_std\)\]/, 'j-block is no_std outside tests');
like($block, qr/pub const BLOCK_SIZE: usize = 512;/, 'blocks are 512 bytes');
like($block, qr/pub trait BlockDevice/, 'the BlockDevice seam is exported');
like($block, qr/pub struct MemBlockDevice/, 'with the RAM-backed test device');
like($block, qr/fn reads_and_writes_blocks/, 'and its read/write test');

my $fs = read_file("$root/kernel/crates/j-fs/src/lib.rs");
like($fs, qr/#!\[cfg_attr\(not\(test\), no_std\)\]/, 'j-fs is no_std outside tests');
like($fs, qr/use j_block::BLOCK_SIZE;/, 'j-fs uses the j-block block size');
like($fs, qr/MAGIC: \[u8; 8\] = \*b"JSEEDIMG"/, 'the seed image magic is JSEEDIMG');
like($fs, qr/pub fn build_seed_image/, 'the seed image builder is exported');
like($fs, qr/pub fn parse\(image: &'a \[u8\]\)/, 'the parser borrows the image');
like($fs, qr/pub fn checksum\(bytes: &\[u8\]\) -> u32/, 'with an FNV-1a checksum');
like($fs, qr/fn round_trip_reads_files/, 'and a round-trip test');
like($fs, qr/fn refuses_bad_checksum/, 'with checksum refusal');
like($fs, qr/fn refuses_bad_magic_version_and_block_size/, 'and header refusal');
like(read_file("$root/docs/j-kernel.md"), qr/Parallel slice.*Seed filesystem.*built/s,
	'the roadmap records the parallel seed slice built');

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
	my $out = `'$cargo' test --offline --manifest-path '$manifest' -p j-block -p j-fs 2>&1`;
	is($? >> 8, 0, 'cargo test -p j-block -p j-fs passes') or diag($out);
	like($out, qr/test result: ok\. 4 passed; 0 failed/, 'the j-block tests ran');
	like($out, qr/test result: ok\. 8 passed; 0 failed/, 'the j-fs tests ran');
	like($out, qr/reads_and_writes_blocks/, 'block read/write is covered');
	like($out, qr/round_trip_reads_files/, 'and the seed image round trip');
}

done_testing();

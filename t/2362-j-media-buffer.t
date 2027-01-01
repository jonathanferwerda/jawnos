# tests-for: kernel/Cargo.toml kernel/Cargo.lock kernel/crates/j-media/Cargo.toml kernel/crates/j-media/src/lib.rs docs/j-kernel.md
# covers:    J parallel slice 6a: the host-testable, no_std, allocation-free
#            media buffer-descriptor and audio DMA-ring helpers in j-media
#            (bounded descriptor table with owner and attenuated grant tokens,
#            check/revoke/update_valid_range/destroy and deterministic
#            slot-order iteration; DMA ring fill/consume/wrap with bounded
#            ring-full, ring-empty and zero-transfer refusals).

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
like(read_file($manifest), qr/"crates\/(?:j-media|\*)"/, 'j-media is covered by the kernel workspace members');
my $crate_manifest = read_file("$root/kernel/crates/j-media/Cargo.toml");
like($crate_manifest, qr/^name = "j-media"$/m, 'j-media manifest names j-media');
unlike($crate_manifest, qr/^\[dependencies\]/m, 'j-media has no dependencies');
my $lock = read_file("$root/kernel/Cargo.lock");
like($lock, qr/name = "j-media"\nversion = "0\.1\.0"/, 'the kernel lock records j-media');
my $lib = read_file("$root/kernel/crates/j-media/src/lib.rs");
like($lib, qr/#!\[cfg_attr\(not\(test\), no_std\)\]/, 'j-media is no_std outside tests');
like($lib, qr/pub const MAX_DESCRIPTORS: usize = 16;/, 'the descriptor table is bounded');
like($lib, qr/pub const MAX_GRANTS: usize = 32;/, 'the grant table is bounded');
like($lib, qr/pub const OP_READ: u32 = 1 << 0;/, 'the read operation right exists');
like($lib, qr/pub const OP_WRITE: u32 = 1 << 1;/, 'the write operation right exists');
like($lib, qr/pub const OP_GRANT: u32 = 1 << 2;/, 'the owner-only grant right exists');
like($lib, qr/pub const OP_ALL: u32 = OP_READ \| OP_WRITE;/, 'the data-op mask exists');
like($lib, qr/pub const FORMAT_PCM_S16_LE:/, 'format tags exist');
like($lib, qr/pub enum MediaError/, 'the error type is bounded');
for my $variant (qw(TableFull NoDescriptor BadRange BadToken WrongService RightsDenied GrantExists NoGrant BadOp ZeroRing RingFull RingEmpty ZeroTransfer)) {
	like($lib, qr/^\t${variant},$/m, "MediaError has $variant");
}
like($lib, qr/pub struct BufferSpec \{/, 'buffer specs exist');
like($lib, qr/pub struct BufferDesc \{/, 'buffer descriptors exist');
like($lib, qr/pub fn valid_address\(&self\)/, 'the descriptor reports the valid DMA address');
like($lib, qr/pub struct MediaBuffers \{/, 'the bounded buffer table exists');
like($lib, qr/pub fn create\(&mut self, spec: BufferSpec\)/, 'create is exported');
like($lib, qr/pub fn grant\(/, 'grant is exported');
like($lib, qr/pub fn check\(/, 'check is exported');
like($lib, qr/pub fn update_valid_range\(/, 'the valid-range update is exported');
like($lib, qr/pub fn revoke\(/, 'revoke is exported');
like($lib, qr/pub fn revoke_token\(/, 'revoke_token is exported');
like($lib, qr/pub fn revoke_service\(/, 'revoke_service is exported');
like($lib, qr/pub fn destroy\(/, 'destroy is exported');
like($lib, qr/pub fn iter\(&self\)/, 'deterministic iteration is exported');
like($lib, qr/pub struct DmaRing \{/, 'the DMA ring helper exists');
like($lib, qr/pub fn fill\(/, 'ring fill is exported');
like($lib, qr/pub fn queue\(/, 'the queue alias is exported');
like($lib, qr/pub fn consume\(/, 'ring consume is exported');
like($lib, qr/pub fn frame_offset\(/, 'the frame byte offset is exported');
like($lib, qr/pub fn free_frames\(/, 'free frames are exposed');
like($lib, qr/pub fn queued_frames\(/, 'queued frames are exposed');
unlike($lib, qr/\b(?:Vec|Box|String|alloc::)/, 'the crate never allocates');
like($lib, qr/fn buffer_descriptor_grant_check_revoke_across_services/, 'the grant/check/revoke test is present');
like($lib, qr/fn attenuated_token_refuses_wider_ops_and_delegation/, 'the attenuation test is present');
like($lib, qr/fn revoke_service_and_destroy_free_descriptors/, 'the revoke-service/destroy test is present');
like($lib, qr/fn descriptor_table_full_is_refused/, 'the descriptor-full refusal test is present');
like($lib, qr/fn grant_table_full_is_refused/, 'the grant-full refusal test is present');
like($lib, qr/fn deterministic_descriptor_iteration/, 'the deterministic iteration test is present');
like($lib, qr/fn valid_range_updates_require_write/, 'the valid-range test is present');
like($lib, qr/fn bad_buffer_specs_are_refused/, 'the bad-spec refusal test is present');
like($lib, qr/fn dma_ring_fill_consume_wrap_and_errors/, 'the DMA ring fill/consume/wrap/error test is present');
like($lib, qr/fn dma_ring_wraps_across_cycles/, 'the DMA ring multi-cycle wrap test is present');
my $doc = read_file("$root/docs/j-kernel.md");
like($doc, qr/Parallel slice.*Media DMA-ring.*buffer-descriptor crate \(6a\)/s, 'the roadmap carries the 6a slice');
like($doc, qr/Media DMA-ring and buffer-descriptor crate \(6a\).{0,600}\*\*Status:\*\* built/s, 'the roadmap records the 6a crate built');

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
	my $out = `'$cargo' test --offline --manifest-path '$manifest' -p j-media 2>&1`;
	is($? >> 8, 0, 'cargo test -p j-media passes') or diag($out);
	like($out, qr/test result: ok\. 10 passed; 0 failed/, 'the j-media tests ran');
	like($out, qr/buffer_descriptor_grant_check_revoke_across_services/, 'descriptor grant/check/revoke across services is covered');
	like($out, qr/dma_ring_fill_consume_wrap_and_errors/, 'and the DMA ring fill/consume/wrap refusals');
}

done_testing();

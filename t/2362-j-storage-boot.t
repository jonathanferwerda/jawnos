# tests-for: kernel/Cargo.toml kernel/Cargo.lock kernel/crates/j-block/src/lib.rs kernel/crates/j-virtio-blk/Cargo.toml kernel/crates/j-virtio-blk/src/lib.rs kernel/crates/j-core/Cargo.toml kernel/crates/j-core/src/storage.rs kernel/crates/j-core/src/lib.rs kernel/crates/j-core/src/selftest.rs docs/j-kernel.md
# covers:    J slice 2 storage: the virtio-blk first block driver
#            (request header, status mapping, BlockDevice over a transport
#            seam, host tests) and the kernel storage path over j-block/j-fs/
#            j-state (seed mount/read, state partition format/open, append,
#            recovery discarding a torn tail) run by the QEMU selftest.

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
my $lock = read_file("$root/kernel/Cargo.lock");
like($lock, qr/name = "j-virtio-blk"\nversion = "0\.1\.0"/, 'the kernel lock records j-virtio-blk');

my $blk_manifest = read_file("$root/kernel/crates/j-virtio-blk/Cargo.toml");
like($blk_manifest, qr/^name = "j-virtio-blk"$/m, 'j-virtio-blk manifest names the crate');
like($blk_manifest, qr/^j-block = \{ path = "\.\.\/j-block" \}$/m, 'j-virtio-blk depends on the j-block seam');
like($blk_manifest, qr/^j-virtio = \{ path = "\.\.\/j-virtio" \}$/m, 'j-virtio-blk depends on the split virtqueue');
my $blk = read_file("$root/kernel/crates/j-virtio-blk/src/lib.rs");
like($blk, qr/#!\[cfg_attr\(not\(test\), no_std\)\]/, 'j-virtio-blk is no_std outside tests');
like($blk, qr/pub const REQ_IN: u32 = 0;/, 'virtio-blk REQ_IN is exported');
like($blk, qr/pub const REQ_OUT: u32 = 1;/, 'virtio-blk REQ_OUT is exported');
like($blk, qr/pub const STATUS_OK: u8 = 0;/, 'status OK exists');
like($blk, qr/pub const STATUS_IOERR: u8 = 1;/, 'status IOERR exists');
like($blk, qr/pub const STATUS_UNSUPP: u8 = 2;/, 'status UNSUPP exists');
like($blk, qr/pub fn encode_request\(/, 'request header encoding is exported');
like($blk, qr/pub fn decode_request\(/, 'request header decoding is exported');
like($blk, qr/pub fn status_result\(/, 'status decoding is exported');
like($blk, qr/pub trait BlkTransport/, 'the transport seam exists');
like($blk, qr/pub struct VirtioBlk/, 'the VirtioBlk block device exists');
like($blk, qr/impl<T: BlkTransport> BlockDevice for VirtioBlk<T>/, 'VirtioBlk implements the j-block BlockDevice');
like($blk, qr/fn block_device_reads_and_writes_through_the_transport/, 'the transport read/write test is present');
like($blk, qr/fn state_journal_runs_over_the_virtio_block_device/, 'and the journal-over-virtio-blk test');

my $block = read_file("$root/kernel/crates/j-block/src/lib.rs");
like($block, qr/^#!\[cfg_attr\(not\(test\), no_std\)\]/m, 'j-block stays no_std');
like($block, qr/\bIo,/, 'BlockError carries an I/O failure');

my $storage = read_file("$root/kernel/crates/j-core/src/storage.rs");
like($storage, qr/pub enum StorageError/, 'the kernel storage error is bounded');
like($storage, qr/pub fn mount_seed\(/, 'mount_seed is exported');
like($storage, qr/pub fn read_seed_file\(/, 'read_seed_file is exported');
like($storage, qr/pub fn mount_state\(/, 'mount_state opens/formats the state partition');
like($storage, qr/pub fn append_state\(/, 'append_state commits a record');
like($storage, qr/pub fn recover_state_into\(/, 'recover_state_into replays the committed prefix');
like($storage, qr/pub fn selftest\(\) -> Result<\(\), &'static str>/, 'storage has an in-kernel selftest');
like($storage, qr/write torn tail/, 'the selftest simulates a power cut with a torn tail');
like($storage, qr/torn tail not discarded/, 'and asserts the torn tail is discarded');
my $core_manifest = read_file("$root/kernel/crates/j-core/Cargo.toml");
like($core_manifest, qr/^j-block = \{ path = "\.\.\/j-block" \}$/m, 'j-core depends on j-block');
like($core_manifest, qr/^j-fs = \{ path = "\.\.\/j-fs" \}$/m, 'j-core depends on j-fs');
like($core_manifest, qr/^j-state = \{ path = "\.\.\/j-state" \}$/m, 'j-core depends on j-state');
my $core_lib = read_file("$root/kernel/crates/j-core/src/lib.rs");
like($core_lib, qr/^pub mod storage;$/m, 'j-core exports the storage module');
my $selftest = read_file("$root/kernel/crates/j-core/src/selftest.rs");
like($selftest, qr/report\.record\("storage", storage::selftest\(\)\);/, 'run_all records the storage selftest');
my $doc = read_file("$root/docs/j-kernel.md");
like($doc, qr/### Slice 2 — Storage mechanism and the seed filesystem/, 'the roadmap carries Slice 2');
like($doc, qr/### Slice 2 — Storage mechanism and the seed filesystem.*built 2027-01-01/s, 'the roadmap records the slice 2 storage mechanisms built');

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
	my $out = `'$cargo' test --offline --manifest-path '$manifest' -p j-virtio-blk -p j-block -p j-fs -p j-state 2>&1`;
	is($? >> 8, 0, 'cargo test -p j-virtio-blk (and the storage crates) passes') or diag($out);
	like($out, qr/test result: ok\. 10 passed; 0 failed/, 'the j-virtio-blk tests ran');
	like($out, qr/block_device_reads_and_writes_through_the_transport/, 'block read/write over the transport is covered');
	like($out, qr/state_journal_runs_over_the_virtio_block_device/, 'and the journal over the virtio block device');
}

# The QEMU selftest proves the seed mount, state open and torn-tail recovery
# in the kernel itself.
sub find_tool {
	my ($name, @extra) = @_;
	my @dirs = split /:/, ($ENV{'PATH'} || '');
	push @dirs, @extra;
	for my $dir (@dirs) {
		next unless length $dir;
		return "$dir/$name" if -x "$dir/$name";
	}
	return '';
}
my $rustc = $ENV{'RUSTC'} || find_tool('rustc', "$ENV{'HOME'}/.cargo/bin");
my $qemu = $ENV{'QEMU'} || find_tool('qemu-system-x86_64', '/usr/bin');
my $ovmf = $ENV{'OVMF'} || '';
if (!length $ovmf) {
	for my $path ('/usr/share/ovmf/OVMF.fd', '/usr/share/OVMF/OVMF.fd', '/usr/share/qemu/OVMF.fd') {
		if (-f $path) { $ovmf = $path; last; }
	}
}
my $have_target = 0;
if (length $rustc) {
	my $sysroot = `'$rustc' --print sysroot 2>/dev/null`;
	$sysroot =~ s/\s+\z//;
	$have_target = 1 if length $sysroot && -d "$sysroot/lib/rustlib/x86_64-unknown-uefi";
}
my $why = '';
$why ||= 'no cargo toolchain on this machine' unless length $cargo;
$why ||= 'the x86_64-unknown-uefi target is not installed' unless $have_target;
$why ||= 'qemu-system-x86_64 is not available' unless length $qemu;
$why ||= 'no OVMF firmware found' unless length $ovmf;

SKIP: {
	skip $why, 3 if length $why;
	my $target_dir = tempdir(CLEANUP => 1);
	local $ENV{'CARGO_TARGET_DIR'} = $target_dir;
	local $ENV{'CARGO_BUILD_JOBS'} = 2;
	my $out = `'$^X' '$root/scripts/j_kernel.pl' --selftest --timeout 40 2>&1`;
	is($? >> 8, 0, 'the QEMU selftest boot passes') or diag($out);
	like($out, qr/^J: selftest storage ok$/m, 'the in-kernel storage selftest passes');
	unlike($out, qr/^J: selftest \S+ FAIL/m, 'no selftest failed');
}

done_testing();

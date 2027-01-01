# tests-for: kernel/crates/j-virtio-blk/src/legacy.rs kernel/crates/j-virtio-blk/src/lib.rs kernel/crates/j-core/src/virtio_blk.rs kernel/crates/j-core/src/lib.rs kernel/crates/j-core/Cargo.toml scripts/j_kernel.pl docs/j-kernel.md
# covers:    J slice 2 remainder: the legacy virtio-pci PIO block transport
#            (register block, 4096-aligned vring, three-descriptor request
#            chain, bounded polling and used-element validation) in host tests,
#            and the kernel's real PCI virtio-blk state-partition check in
#            QEMU: open the JSTATE1 disk image, recover, append, write a torn
#            tail, re-read and verify.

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

my $legacy = read_file("$root/kernel/crates/j-virtio-blk/src/legacy.rs");
like($legacy, qr/pub trait LegacyRegs/, 'the legacy register seam is exported');
like($legacy, qr/pub const REG_DEVICE_CONFIG: u16 = 0x14;/, 'legacy device config is at 0x14');
like($legacy, qr/pub const REG_QUEUE_NOTIFY: u16 = 0x10;/, 'the queue notify register is at 0x10');
like($legacy, qr/pub const REG_QUEUE_PFN: u16 = 0x08;/, 'the queue PFN register is at 0x08');
like($legacy, qr/pub const VRING_ALIGN: usize = 4096;/, 'the legacy vring is 4096-aligned');
like($legacy, qr/pub const MAX_QUEUE_SIZE: u16 = 1024;/, 'the driver accepts up to a 1024-descriptor queue');
like($legacy, qr/pub struct LegacyBlk/, 'LegacyBlk exists');
like($legacy, qr/impl<'a, R: LegacyRegs> BlockDevice for LegacyBlk/, 'LegacyBlk implements the j-block BlockDevice');
like($legacy, qr/pub enum LegacyError/, 'the transport error is bounded');
for my $variant (qw(BadQueueSize Misaligned DeviceFailed Timeout BadUsed OutOfRange Io Unsupported)) {
	like($legacy, qr/^\t${variant},$/m, "LegacyError has $variant");
}
like($legacy, qr/elem_id != 0/, 'a bogus used element id is refused');
like($legacy, qr/spins > 20_000_000/, 'the used-ring poll is bounded');
like($legacy, qr/fn legacy_init_and_sector_round_trip/, 'the host round-trip test is present');
like($legacy, qr/fn legacy_request_header_is_little_endian/, 'and the request header test');
like($legacy, qr/fn legacy_out_of_range_and_device_errors/, 'and the error mapping test');
like($legacy, qr/fn legacy_queue_validation/, 'and the queue validation test');

my $blk = read_file("$root/kernel/crates/j-core/src/virtio_blk.rs");
like($blk, qr/VIRTIO_BLK_LEGACY_DEVICE: u16 = 0x1001/, 'the kernel probes the legacy virtio-blk PCI id');
like($blk, qr/impl PortIo for X86PortIo/, 'the PCI config space uses x86 port I/O');
like($blk, qr/impl LegacyRegs for X86LegacyRegs/, 'the legacy BAR uses x86 port I/O');
like($blk, qr/PCI_COMMAND_IO: u32 = 0x0001/, 'the driver enables PCI I/O decoding');
like($blk, qr/PCI_COMMAND_BUS_MASTER: u32 = 0x0004/, 'and bus mastering');
like($blk, qr/Bar::Io \{ base, size \}/, 'only an I/O BAR is accepted');
like($blk, qr/size < REG_WINDOW_MIN/, 'the BAR size is validated');
like($blk, qr/MAX_CHECK_BLOCKS/, 'the device capacity is bounded');
like($blk, qr/J: virtio-blk done ok/, 'the boot check prints its ok marker');
like($blk, qr/J: virtio-blk FAIL/, 'and a bounded failure marker');
like($blk, qr/fn check_state\(/, 'the state partition check is present');
my $lib = read_file("$root/kernel/crates/j-core/src/lib.rs");
like($lib, qr/^pub mod virtio_blk;$/m, 'j-core exports the virtio_blk module');
like($lib, qr/virtio_blk::boot_if_present\(\);/, 'the boot path runs the virtio-blk check');
my $core_manifest = read_file("$root/kernel/crates/j-core/Cargo.toml");
like($core_manifest, qr/^j-pci = \{ path = "\.\.\/j-pci" \}$/m, 'j-core depends on j-pci');
like($core_manifest, qr/^j-virtio-blk = \{ path = "\.\.\/j-virtio-blk" \}$/m, 'j-core depends on j-virtio-blk');
my $runner = read_file("$root/scripts/j_kernel.pl");
like($runner, qr/'--blk-image'/, 'the runner has a --blk-image mode');
like($runner, qr/virtio-blk-pci,drive=jstate,disable-modern=on/, 'the runner attaches a legacy virtio-blk disk');
like($runner, qr/J: virtio-blk done ok/, 'and waits for the virtio-blk done line');
my $doc = read_file("$root/docs/j-kernel.md");
like($doc, qr/### Slice 2 — Storage mechanism and the seed filesystem.*virtio-blk/s,
	'the roadmap records the real virtio-blk transport');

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
	skip 'no cargo toolchain on this machine', 3 unless length $cargo;
	my $target_dir = tempdir(CLEANUP => 1);
	local $ENV{'CARGO_TARGET_DIR'} = $target_dir;
	local $ENV{'CARGO_BUILD_JOBS'} = 2;
	my $out = `'$cargo' test --offline --manifest-path '$manifest' -p j-virtio-blk 2>&1`;
	is($? >> 8, 0, 'cargo test -p j-virtio-blk passes') or diag($out);
	like($out, qr/test result: ok\. 10 passed; 0 failed/, 'the j-virtio-blk host tests ran');
	like($out, qr/legacy_init_and_sector_round_trip/, 'including the legacy transport round trip');
}

my $rustc = $ENV{'RUSTC'} || find_exe('rustc', "$ENV{'HOME'}/.cargo/bin");
my $qemu = $ENV{'QEMU'} || find_exe('qemu-system-x86_64', '/usr/bin');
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
	skip $why, 10 if length $why;
	my $target_dir = tempdir(CLEANUP => 1);
	local $ENV{'CARGO_TARGET_DIR'} = $target_dir;
	local $ENV{'CARGO_BUILD_JOBS'} = 2;
	my $out = `'$^X' '$root/scripts/j_kernel.pl' --blk-image --timeout 60 2>&1`;
	is($? >> 8, 0, 'the virtio-blk state disk QEMU boot passes') or diag($out);
	like($out, qr/^J: virtio-blk pci \S+ iobase=[0-9a-f]+$/m, 'the kernel found the legacy virtio-blk PCI function');
	like($out, qr/^J: virtio-blk capacity=64$/m, 'the device capacity was read from the device config');
	like($out, qr/^J: virtio-blk state open formatted=0 records=1$/m, 'the state partition on the disk opened with its committed record');
	like($out, qr/^J: virtio-blk state recovered replayed=1 last=1$/m, 'the committed record replayed through the disk');
	like($out, qr/^J: virtio-blk append sequence=2$/m, 'a record was written to the disk');
	like($out, qr/^J: virtio-blk verify replayed=2 discarded=61 last=2$/m, 're-reading the disk kept the committed prefix and discarded the torn tail');
	like($out, qr/^J: virtio-blk done ok$/m, 'the virtio-blk state check finished ok');
	unlike($out, qr/^J: virtio-blk FAIL/m, 'no virtio-blk check failed');
	like($out, qr/^j_kernel: virtio-blk state disk boot ok$/m, 'the runner reports success');
}

done_testing();

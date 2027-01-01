# tests-for: kernel/crates/j-core/src/drivers.rs kernel/crates/j-core/src/driver_service.rs kernel/crates/j-core/src/ring3.rs kernel/crates/j-core/src/lib.rs kernel/crates/j-core/Cargo.toml kernel/crates/j-drivers/src/lib.rs scripts/j_kernel.pl docs/j-kernel.md
# covers:    J slice 3 remainder: the kernel HAL hookup (j-core/src/drivers.rs)
#            over the boot PCI scan - register enumerated devices, bind two
#            driver services to two legacy virtio-blk disks, check per-service
#            MMIO/DMA confinement, IRQ routing and unbind revocation in QEMU,
#            plus the malformed-input host tests in j-drivers.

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

my $drivers = read_file("$root/kernel/crates/j-core/src/drivers.rs");
like($drivers, qr/impl PortIo for X86PciIo/, 'the boot PCI scan uses x86 port I/O');
like($drivers, qr/fn read_config\(/, 'the 256-byte PCI config image is read');
like($drivers, qr/fn irq_identity\(/, 'a device IRQ identity is derived, falling back from an unassigned line');
like($drivers, qr/j_drivers::virtio_info\(/, 'virtio devices are classified through the HAL helper');
like($drivers, qr/hal\.register_device\(/, 'every enumerated device is registered in the HAL');
like($drivers, qr/fn run_check\(/, 'the two-service proof is present');
like($drivers, qr/hal\.bind\(&manifest_one\)/, 'service 1 binds through the HAL');
like($drivers, qr/hal\.bind\(&manifest_two\)/, 'service 2 binds through the HAL');
like($drivers, qr/check_mmio_access\(2, 0xB2, base_one, len_one\) != Err\(HalError::AccessDenied\)/, 'service 2 is refused device 1 MMIO');
like($drivers, qr/check_mmio_access\(1, 0xA1, base_two, len_two\) != Err\(HalError::AccessDenied\)/, 'service 1 is refused device 2 MMIO');
like($drivers, qr/check_dma_access\(1, 0xA1, DMA_WINDOW_ONE \+ DMA_WINDOW_LEN, 0x1000\) != Err\(HalError::AccessDenied\)/, 'DMA outside the grant is refused');
like($drivers, qr/hal\.irq_owner\(irq\) != Some\(1\)/, 'the IRQ routes only to the granted service');
like($drivers, qr/hal\.unbind\(one, 1\)/, 'unbind revokes the grants');
like($drivers, qr/J: drivers done ok/, 'the boot proof prints its ok marker');
like($drivers, qr/J: drivers FAIL/, 'and a bounded failure marker');
my $lib = read_file("$root/kernel/crates/j-core/src/lib.rs");
like($lib, qr/^pub mod drivers;$/m, 'j-core exports the drivers module');
like($lib, qr/^pub mod driver_service;$/m, 'j-core exports the ring-3 driver service module');
my $ds = read_file("$root/kernel/crates/j-core/src/driver_service.rs");
like($ds, qr/pub fn sys_bind\(/, 'the ring-3 bind syscall exists');
like($ds, qr/pub fn sys_check\(/, 'the ring-3 MMIO/DMA check syscall exists');
like($ds, qr/pub fn sys_irq\(/, 'the ring-3 IRQ line syscall exists');
like($ds, qr/pub const CAP_DRIVER_GRANT: u32 = 0x0002_0000;/, 'the DRIVER_GRANT capability gates the driver syscalls');
like($ds, qr/E_NO_CAPABILITY/, 'a caller without the capability is refused');
like($ds, qr/journal|fn check_services/, 'the kernel checks the user-written results');
my $ring3 = read_file("$root/kernel/crates/j-core/src/ring3.rs");
like($ring3, qr/pub const SYS_DRIVER_BIND: u64 = 7;/, 'ring3 dispatches syscall 7 (driver bind)');
like($ring3, qr/pub const SYS_DRIVER_CHECK: u64 = 8;/, 'ring3 dispatches syscall 8 (driver check)');
like($ring3, qr/pub const SYS_DRIVER_IRQ: u64 = 9;/, 'ring3 dispatches syscall 9 (driver irq)');
like($lib, qr/drivers::boot_if_present\(\);/, 'the boot path runs the HAL proof');
my $core_manifest = read_file("$root/kernel/crates/j-core/Cargo.toml");
like($core_manifest, qr/^j-drivers = \{ path = "\.\.\/j-drivers" \}$/m, 'j-core depends on j-drivers');
like($core_manifest, qr/^j-virtio-pci = \{ path = "\.\.\/j-virtio-pci" \}$/m, 'j-core depends on j-virtio-pci');
my $jd = read_file("$root/kernel/crates/j-drivers/src/lib.rs");
like($jd, qr/pub fn virtio_info\(/, 'j-drivers classifies modern and legacy virtio configs');
like($jd, qr/pub fn device_irq\(/, 'j-drivers exposes the device IRQ identity');
like($jd, qr/pub fn bar_window_of\(/, 'and the device BAR windows');
like($jd, qr/fn legacy_virtio_config_is_classified_without_caps/, 'the legacy virtio classification test is present');
my $runner = read_file("$root/scripts/j_kernel.pl");
like($runner, qr/'--drivers'/, 'the runner has a --drivers mode');
like($runner, qr/J: drivers done ok/, 'and waits for the drivers done line');
like($runner, qr/virtio-blk-pci,drive=jstate,disable-modern=on/, 'attaching the first legacy virtio-blk disk');
like($runner, qr/virtio-blk-pci,drive=jother,disable-modern=on/, 'and the second legacy virtio-blk disk');
my $doc = read_file("$root/docs/j-kernel.md");
like($doc, qr/### Slice 3 — HAL and the user-space driver framework.*drivers\.rs/s, 'the roadmap records the kernel HAL hookup');

my $rustc = $ENV{'RUSTC'} || '';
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
my $cargo = $ENV{'CARGO'} || find_tool('cargo', "$ENV{'HOME'}/.cargo/bin");
$rustc = $ENV{'RUSTC'} || find_tool('rustc', "$ENV{'HOME'}/.cargo/bin");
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
	skip $why, 13 if length $why;
	my $target_dir = tempdir(CLEANUP => 1);
	local $ENV{'CARGO_TARGET_DIR'} = $target_dir;
	local $ENV{'CARGO_BUILD_JOBS'} = 2;
	# One retry absorbs a heavily loaded box where a QEMU boot can be
	# starved past the runner limit; the boot itself is deterministic.
	my $out = '';
	my $code = 1;
	for my $attempt (1, 2) {
		$out = `'$^X' '$root/scripts/j_kernel.pl' --drivers --timeout 240 2>&1`;
		$code = $? >> 8;
		last if $code == 0 && $out =~ /^J: drivers ring3 ok$/m;
		diag("drivers QEMU attempt $attempt failed (exit $code)") if $attempt == 1;
	}
	is($code, 0, 'the drivers HAL QEMU proof passes') or diag($out);
	like($out, qr/^J: drivers devices=\d+$/m, 'the boot PCI scan registered devices');
	like($out, qr/^J: drivers device \d\d:\d\d\.\d class=block$/m, 'the two virtio-blk devices are classified as block');
	like($out, qr/^J: drivers bind service=1 grants=3$/m, 'service 1 bound its BAR, IRQ and DMA window');
	like($out, qr/^J: drivers bind service=2 grants=2$/m, 'service 2 bound its BAR and DMA window');
	like($out, qr/^J: drivers isolation cross=denied$/m, 'neither service can touch the other device MMIO');
	like($out, qr/^J: drivers dma confinement=ok$/m, 'DMA outside a declared window is refused');
	like($out, qr/^J: drivers irq owner=1 line=\d+$/m, 'the IRQ line routes only to service 1');
	like($out, qr/^J: drivers unbind revoke=ok$/m, 'unbind revokes every grant');
	like($out, qr/^J: drivers done ok$/m, 'the drivers proof finished ok');
	like($out, qr/^J: drivers ring3 ok$/m, 'the ring-3 driver services bound the devices and passed isolation/IRQ/DMA checks');
	unlike($out, qr/^J: drivers FAIL/m, 'no drivers proof step failed');
	like($out, qr/^j_kernel: drivers HAL proof ok$/m, 'the runner reports success');
}

done_testing();

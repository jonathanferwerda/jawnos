# tests-for: kernel/Cargo.toml kernel/Cargo.lock kernel/crates/j-drivers/Cargo.toml kernel/crates/j-drivers/src/lib.rs docs/j-kernel.md
# covers:    J slice 3 (host-testable HAL/driver-framework core): the j-drivers
#            crate - driver-service manifests, HAL grant binding over j-grant
#            with rollback, per-service MMIO/DMA/IRQ confinement (a driver
#            bound to one device cannot touch another's MMIO), and virtio
#            PCI-config binding over j-virtio-pci.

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
my $crate_manifest = read_file("$root/kernel/crates/j-drivers/Cargo.toml");
like($crate_manifest, qr/^name = "j-drivers"$/m, 'j-drivers manifest names the crate');
like($crate_manifest, qr/^j-grant = \{ path = "\.\.\/j-grant" \}$/m, 'j-drivers depends on j-grant');
like($crate_manifest, qr/^j-pci = \{ path = "\.\.\/j-pci" \}$/m, 'j-drivers depends on j-pci');
like($crate_manifest, qr/^j-virtio-pci = \{ path = "\.\.\/j-virtio-pci" \}$/m, 'j-drivers depends on j-virtio-pci');
my $lock = read_file("$root/kernel/Cargo.lock");
like($lock, qr/name = "j-drivers"\nversion = "0\.1\.0"/, 'the kernel lock records j-drivers');
my $lib = read_file("$root/kernel/crates/j-drivers/src/lib.rs");
like($lib, qr/#!\[cfg_attr\(not\(test\), no_std\)\]/, 'j-drivers is no_std outside tests');
like($lib, qr/pub struct DriverManifest/, 'driver manifests exist');
like($lib, qr/pub struct Hal/, 'the HAL exists');
like($lib, qr/pub fn register_device\(/, 'the HAL registers enumerated devices');
like($lib, qr/pub fn bind\(&mut self, manifest: &DriverManifest\)/, 'the HAL binds a manifest');
like($lib, qr/pub fn unbind\(/, 'the HAL unbinds and revokes');
like($lib, qr/pub fn check_mmio_access\(/, 'MMIO access is checked against the service grant');
like($lib, qr/pub fn check_dma_access\(/, 'DMA access is checked against the service grant');
like($lib, qr/pub fn irq_owner\(/, 'IRQ routing names only the granting service');
like($lib, qr/pub fn parse_virtio_config\(/, 'virtio PCI config parsing is exported');
like($lib, qr/pub fn virtio_info\(/, 'legacy and modern virtio config classification is exported');
like($lib, qr/pub fn device_irq\(/, 'the HAL exposes a device IRQ identity');
like($lib, qr/pub fn bar_window_of\(/, 'and its BAR windows');
like($lib, qr/pub const MAX_DMA_WINDOW: u64 = 1 << 30;/, 'DMA windows are bounded');
like($lib, qr/pub const MAX_PHYS_ADDR: u64 = 1 << 52;/, 'physical windows are bounded');
like($lib, qr/revoke_service\(manifest\.service\)/, 'a refused bind rolls back every grant');
like($lib, qr/fn driver_service_cannot_touch_another_devices_mmio/, 'the cross-device MMIO isolation test is present');
like($lib, qr/fn undeclared_bar_class_and_rollback_refusals/, 'and the undeclared/rollback refusal test');
like($lib, qr/fn bind_grants_declared_resources_and_routes_them/, 'and the grant/routing test');
like($lib, qr/fn malformed_config_and_windows_are_refused/, 'and the malformed-config refusal test');
unlike($lib, qr/\b(?:Vec|Box|String|alloc::)/, 'the crate never allocates');
my $doc = read_file("$root/docs/j-kernel.md");
like($doc, qr/### Slice 3 — HAL and the user-space driver framework/, 'the roadmap carries Slice 3');
like($doc, qr/### Slice 3 — HAL and the user-space driver framework.*j-drivers/s, 'the roadmap records the j-drivers HAL framework');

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
	my $out = `'$cargo' test --offline --manifest-path '$manifest' -p j-drivers 2>&1`;
	is($? >> 8, 0, 'cargo test -p j-drivers passes') or diag($out);
	like($out, qr/test result: ok\. 7 passed; 0 failed/, 'the j-drivers tests ran');
	like($out, qr/driver_service_cannot_touch_another_devices_mmio/, 'cross-device MMIO isolation is covered');
	like($out, qr/undeclared_bar_class_and_rollback_refusals/, 'and undeclared-resource rollback refusal');
}

done_testing();

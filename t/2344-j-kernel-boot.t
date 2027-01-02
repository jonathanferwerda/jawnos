# tests-for: kernel/Cargo.toml kernel/Cargo.lock kernel/crates/j-core/Cargo.toml kernel/crates/j-core/src/lib.rs kernel/crates/j-core/src/cpu.rs kernel/crates/j-core/src/serial.rs kernel/crates/j-core/src/tick.rs kernel/crates/j-core/src/panics.rs kernel/crates/j-boot/Cargo.toml kernel/crates/j-boot/src/main.rs scripts/j_kernel.pl docs/j-kernel.md docs/roadmap.md .gitignore
# covers:    J slice 0: the kernel/ no_std workspace, the x86_64 UEFI entry, the
#            COM1 serial console, panic handler and rdtsc tick; the runner builds
#            the PE32+ image and boots it under OVMF/QEMU to a serial banner and
#            a timer tick.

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
my $script = "$root/scripts/j_kernel.pl";

# --- static contract --------------------------------------------------------
ok(-f $manifest, 'kernel/Cargo.toml exists');
my $workspace = -f $manifest ? read_file($manifest) : '';
like($workspace, qr/"crates\/(?:j-core|\*)"/, 'j-core joins the kernel workspace under the crates/* glob');
like($workspace, qr/"crates\/(?:j-hal|\*)"/, 'j-hal joins the kernel workspace under the crates/* glob');
like($workspace, qr/"crates\/(?:j-boot|\*)"/, 'j-boot joins the kernel workspace under the crates/* glob');
like($workspace, qr/panic = "abort"/, 'the kernel profiles abort on panic');
unlike($workspace, qr/jawnkernel/i, 'the kernel is named J, not jawnkernel');

my $core_manifest = read_file("$root/kernel/crates/j-core/Cargo.toml");
like($core_manifest, qr/^name = "j-core"$/m, 'j-core manifest names j-core');
my ($core_deps) = $core_manifest =~ /^\[dependencies\]\s*\n(.*?)(?:\n\[|\z)/ms;
$core_deps //= '';
my @core_dep_lines = grep { /\S/ } split /\n/, $core_deps;
is_deeply(\@core_dep_lines, [
	'j-hal = { path = "../j-hal" }',
	'j-handoff = { path = "../j-handoff" }',
	'j-reload = { path = "../j-reload" }',
	'j-block = { path = "../j-block" }',
	'j-fs = { path = "../j-fs" }',
	'j-state = { path = "../j-state" }',
		'j-pci = { path = "../j-pci" }',
		'j-virtio-blk = { path = "../j-virtio-blk" }',
		'j-drivers = { path = "../j-drivers" }',
		'j-virtio-pci = { path = "../j-virtio-pci" }',
		'j-net = { path = "../j-net" }',
		'j-socket = { path = "../j-socket" }',
		'j-route = { path = "../j-route" }',
		'j-virtio-net = { path = "../j-virtio-net" }',
		'j-display = { path = "../j-display" }',
		'j-input = { path = "../j-input" }',
		'j-vpn-l3 = { path = "../j-vpn-l3" }',
		'j-media = { path = "../j-media" }',
		'j-media-router = { path = "../j-media-router" }',
		'j-acpi = { path = "../j-acpi" }',
		'j-gpu = { path = "../j-gpu" }',
		'j-power = { path = "../j-power" }',
		'j-nvme = { path = "../j-nvme" }',
		'j-ahci = { path = "../j-ahci" }',
		'j-nic = { path = "../j-nic" }'],
	'j-core depends only on internal j-* path crates');
like(read_file("$root/kernel/crates/j-boot/Cargo.toml"), qr/^name = "j-boot"$/m,
	'j-boot manifest names j-boot');

my $lib = read_file("$root/kernel/crates/j-core/src/lib.rs");
like($lib, qr/^#!\[no_std\]$/m, 'j-core is no_std');
like($lib, qr/pub fn boot_main\(\) -> !/, 'boot_main owns the boot loop');
like($lib, qr/J: boot/, 'the boot banner is printed');
like($lib, qr/J: tick \{\}/, 'and each timer tick is printed');
like(read_file("$root/kernel/crates/j-core/src/serial.rs"), qr/const COM1: u16 = 0x3F8;/,
	'the serial console is COM1');
like(read_file("$root/kernel/crates/j-core/src/serial.rs"), qr/impl Write for Console/,
	'the console implements core::fmt::Write');
like(read_file("$root/kernel/crates/j-core/src/tick.rs"), qr/rdtsc/,
	'the tick reads the time-stamp counter');
like(read_file("$root/kernel/crates/j-core/src/tick.rs"), qr/pub const TICK_CYCLES/,
	'with a bounded tick interval');
like(read_file("$root/kernel/crates/j-core/src/panics.rs"), qr/#\[panic_handler\]/,
	'the panic handler writes to the console');

my $entry = read_file("$root/kernel/crates/j-boot/src/main.rs");
like($entry, qr/^#!\[no_std\]$/m, 'the boot crate is no_std');
like($entry, qr/^#!\[no_main\]$/m, 'with no Rust main');
like($entry, qr/extern "efiapi" fn efi_main/, 'the x86_64 UEFI entry is efi_main');
like($entry, qr/j_core::boot_with_(?:region|framebuffer)\(/, 'which hands control to j-core');

ok(-f $script, 'scripts/j_kernel.pl exists');
my $runner = -f $script ? read_file($script) : '';
like($runner, qr/x86_64-unknown-uefi/, 'the runner builds for the UEFI target');
like($runner, qr/qemu-system-x86_64/, 'and boots under QEMU');
like($runner, qr/'-serial',\s*'stdio'/, 'with the serial console on stdio');
like($runner, qr/OVMF\.fd/, 'and OVMF firmware');

my $doc = read_file("$root/docs/j-kernel.md");
like($doc, qr/Slice 0.*built/s, 'the roadmap records slice 0 as built');
like($doc, qr/kernel\/crates\/j-core/, 'and names the kernel crates');
like(read_file("$root/.gitignore"), qr/^\/kernel\/target\/$/m, 'kernel/target is ignored');

# --- the smoke boot: build the image and boot it under OVMF/QEMU ------------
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
my $rustc = $ENV{'RUSTC'} || find_exe('rustc', "$ENV{'HOME'}/.cargo/bin");
my $qemu = $ENV{'QEMU'} || find_exe('qemu-system-x86_64', '/usr/bin');
my $have_target = 0;
if (length $rustc) {
	my $sysroot = `'$rustc' --print sysroot 2>/dev/null`;
	$sysroot =~ s/\s+\z//;
	$have_target = 1 if length $sysroot && -d "$sysroot/lib/rustlib/x86_64-unknown-uefi";
}
my $ovmf = $ENV{'OVMF'} || '';
if (!length $ovmf) {
	for my $path (
		'/usr/share/ovmf/OVMF.fd',
		'/usr/share/OVMF/OVMF.fd',
		'/usr/share/qemu/OVMF.fd',
	) {
		if (-f $path) { $ovmf = $path; last; }
	}
}
my $why = '';
$why ||= 'no cargo toolchain on this machine' unless length $cargo;
$why ||= 'the x86_64-unknown-uefi target is not installed' unless $have_target;
$why ||= 'qemu-system-x86_64 is not available' unless length $qemu;
$why ||= 'no OVMF firmware found' unless length $ovmf;

SKIP: {
	skip $why, 4 if length $why;
	my $target_dir = tempdir(CLEANUP => 1);
	local $ENV{'CARGO_TARGET_DIR'} = $target_dir;
	local $ENV{'CARGO_BUILD_JOBS'} = 2;
	my $out = `'$^X' '$script' --run --timeout 25 2>&1`;
	my $code = $? >> 8;
	is($code, 0, 'the runner boots J under OVMF/QEMU') or diag($out);
	ok(-f "$target_dir/x86_64-unknown-uefi/release/j-boot.efi",
		'and built the PE32+ UEFI image');
	like($out, qr/^J: boot$/m, 'the serial console prints the J boot banner');
	like($out, qr/^J: tick 1$/m, 'and reports the first timer tick');
}

done_testing();

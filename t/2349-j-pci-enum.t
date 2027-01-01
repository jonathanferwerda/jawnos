# tests-for: kernel/Cargo.toml kernel/Cargo.lock kernel/crates/j-pci/Cargo.toml kernel/crates/j-pci/src/lib.rs docs/j-kernel.md
# covers:    J parallel slice 3a: the host-testable PCI config-space enumerator
#            (PortIo seam, 0xCF8/0xCFC config read, vendor probe, multi-function
#            scan, I/O/MMIO32/MMIO64 BAR decode with size probing).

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
like(read_file($manifest), qr/"crates\/(?:j-pci|\*)"/, 'j-pci is covered by the kernel workspace members');
my $crate_manifest = read_file("$root/kernel/crates/j-pci/Cargo.toml");
like($crate_manifest, qr/^name = "j-pci"$/m, 'j-pci manifest names j-pci');
unlike($crate_manifest, qr/^\[dependencies\]/m, 'j-pci has no dependencies');
my $lib = read_file("$root/kernel/crates/j-pci/src/lib.rs");
like($lib, qr/#!\[cfg_attr\(not\(test\), no_std\)\]/, 'j-pci is no_std outside tests');
like($lib, qr/pub trait PortIo/, 'the PortIo seam is exported');
like($lib, qr/pub const CONFIG_ADDRESS: u16 = 0x0cf8;/, 'the config address port is 0xCF8');
like($lib, qr/pub fn config_address/, 'config addresses are encoded');
like($lib, qr/pub enum Bar/, 'the BAR kinds are exported');
like($lib, qr/Memory64 \{ base: u64, size: u64 \}/, 'including 64-bit MMIO');
like($lib, qr/pub fn probe\(/, 'probe returns one function');
like($lib, qr/pub fn for_each_bus/, 'and the multi-function bus scan is exported');
like($lib, qr/fn bar_decode_covers_io_mmio32_and_mmio64/, 'the BAR decode test is present');
like($lib, qr/fn multifunction_scan_visits_each_function/, 'and the multi-function scan test');
like(read_file("$root/docs/j-kernel.md"), qr/Parallel slice.*PCI config-space enumerator.*built/s,
	'the roadmap records the parallel PCI slice built');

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
	my $out = `'$cargo' test --offline --manifest-path '$manifest' -p j-pci 2>&1`;
	is($? >> 8, 0, 'cargo test -p j-pci passes') or diag($out);
	like($out, qr/test result: ok\. 8 passed; 0 failed/, 'the j-pci tests ran');
	like($out, qr/bar_decode_covers_io_mmio32_and_mmio64/, 'BAR decode is covered');
	like($out, qr/absent_function_returns_none/, 'and absent functions');
}

done_testing();

# tests-for: kernel/Cargo.toml kernel/Cargo.lock kernel/crates/j-virtio-pci/Cargo.toml kernel/crates/j-virtio-pci/src/lib.rs docs/j-kernel.md
# covers:    J parallel slice 3d: the host-testable virtio PCI capability parser
#            (vendor/device type, capability walk, virtio caps, refusal cases).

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
like(read_file($manifest), qr/"crates\/(?:j-virtio-pci|\*)"/, 'j-virtio-pci is covered by the kernel workspace members');
my $crate_manifest = read_file("$root/kernel/crates/j-virtio-pci/Cargo.toml");
like($crate_manifest, qr/^name = "j-virtio-pci"$/m, 'j-virtio-pci manifest names j-virtio-pci');
unlike($crate_manifest, qr/^\[dependencies\]/m, 'j-virtio-pci has no dependencies');
my $lib = read_file("$root/kernel/crates/j-virtio-pci/src/lib.rs");
like($lib, qr/#!\[cfg_attr\(not\(test\), no_std\)\]/, 'j-virtio-pci is no_std outside tests');
like($lib, qr/pub const VIRTIO_VENDOR: u16 = 0x1af4;/, 'the virtio vendor id is 0x1AF4');
like($lib, qr/pub const VIRTIO_CFG_COMMON: u8 = 1;/, 'the common config capability type is exported');
like($lib, qr/pub fn virtio_device_type/, 'device type mapping is exported');
like($lib, qr/pub fn parse_capabilities/, 'capability parsing is exported');
like($lib, qr/pub struct CapList/, 'the bounded CapList is exported');
like($lib, qr/fn parses_common_notify_and_isr_caps/, 'the capability parsing test is present');
like($lib, qr/fn refuses_loop_and_too_many_caps/, 'and the loop/too-many refusal test');
like(read_file("$root/docs/j-kernel.md"), qr/Parallel slice.*Virtio PCI capability parser.*built/s,
	'the roadmap records the parallel virtio-PCI slice built');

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
	my $out = `'$cargo' test --offline --manifest-path '$manifest' -p j-virtio-pci 2>&1`;
	is($? >> 8, 0, 'cargo test -p j-virtio-pci passes') or diag($out);
	like($out, qr/test result: ok\. 6 passed; 0 failed/, 'the j-virtio-pci tests ran');
	like($out, qr/parses_common_notify_and_isr_caps/, 'capability parsing is covered');
	like($out, qr/refuses_bad_or_missing_capability_pointer/, 'and bad capability pointers');
}

done_testing();

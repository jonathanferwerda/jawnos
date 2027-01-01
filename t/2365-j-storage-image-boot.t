# tests-for: kernel/crates/j-core/src/storage.rs kernel/crates/j-core/src/lib.rs scripts/j_kernel.pl docs/j-kernel.md
# covers:    J slice 2 external-image boot: scripts/j_kernel.pl --seed-image builds
#            a JSEEDIMG seed image and a JSTATE1 state image, passes them via
#            QEMU fw_cfg (opt/j/seed, opt/j/state); the kernel reads them over
#            ports 0x510/0x511, mounts the seed read-only, opens the state
#            partition, appends a committed record and survives a simulated
#            power cut with a torn uncommitted tail.

use strict;
use warnings;

use Cwd qw(abs_path);
use File::Temp qw(tempdir);
use FindBin;
use lib "$FindBin::Bin/lib", "t/lib";
use Test::More;
use File::Slurp qw(read_file);

my $root = abs_path("$FindBin::Bin/..");
my $storage = read_file("$root/kernel/crates/j-core/src/storage.rs");
like($storage, qr/pub const FW_CFG_SELECTOR_PORT: u16 = 0x510;/, 'the fw_cfg selector port is 0x510');
like($storage, qr/pub const FW_CFG_DATA_PORT: u16 = 0x511;/, 'the fw_cfg data port is 0x511');
like($storage, qr/pub const FW_CFG_FILE_DIR: u16 = 0x0019;/, 'the fw_cfg file directory selector is 0x19');
like($storage, qr/pub fn fw_file\(name: &str\)/, 'fw_file looks up a directory entry');
like($storage, qr/pub fn fw_file_read\(name: &str, out: &mut \[u8\]\)/, 'fw_file_read copies a bounded file');
like($storage, qr/pub const BOOT_IMAGE_MAX: usize = 32_768;/, 'the boot image buffers are bounded');
like($storage, qr/if size > out\.len\(\) \{\s*return None;/, 'a file larger than the buffer is refused');
like($storage, qr/count > FW_CFG_MAX_FILES/, 'the directory walk is bounded');
like($storage, qr/pub fn boot_if_present\(\)/, 'boot_if_present is exported');
like($storage, qr/pub fn boot_check\(\)/, 'boot_check is exported');
like($storage, qr/opt\/j\/seed/, 'the seed image fw_cfg name is opt/j/seed');
like($storage, qr/opt\/j\/state/, 'the state image fw_cfg name is opt/j/state');
like($storage, qr/J: storage powercut replayed=\{\} discarded=\{\}/, 'the power-cut recovery line is printed');
my $lib = read_file("$root/kernel/crates/j-core/src/lib.rs");
like($lib, qr/selftest::run_all\(\);\s*\}\s*\n\tstorage::boot_if_present\(\);/, 'the boot path runs the storage check after the selftests (skipped only on the opt/j/fast drivers boot)');
my $runner = read_file("$root/scripts/j_kernel.pl");
like($runner, qr/'--seed-image'/, 'the runner has a --seed-image mode');
like($runner, qr/sub build_seed_image \{/, 'the runner builds a JSEEDIMG seed image');
like($runner, qr/sub build_state_image \{/, 'the runner builds a JSTATE1 state image');
like($runner, qr/name=opt\/j\/seed,file=/, 'the runner passes the seed image through fw_cfg');
like($runner, qr/name=opt\/j\/state,file=/, 'the runner passes the state image through fw_cfg');
like($runner, qr/J: storage done ok/, 'the runner waits for the full storage done line');
my $doc = read_file("$root/docs/j-kernel.md");
like($doc, qr/### Slice 2 — Storage mechanism and the seed filesystem.*QEMU fw_cfg/s,
	'the roadmap records the fw_cfg external-image boot');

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
	skip $why, 10 if length $why;
	my $target_dir = tempdir(CLEANUP => 1);
	local $ENV{'CARGO_TARGET_DIR'} = $target_dir;
	local $ENV{'CARGO_BUILD_JOBS'} = 2;
	my $out = `'$^X' '$root/scripts/j_kernel.pl' --seed-image --timeout 60 2>&1`;
	is($? >> 8, 0, 'the seed-image QEMU boot passes') or diag($out);
	like($out, qr/^J: storage boot$/m, 'the storage boot check ran');
	like($out, qr/^J: storage seed mount files=2$/m, 'the external seed image mounted read-only with two files');
	like($out, qr/^J: storage seed read kernel len=21$/m, 'a seed file was read');
	like($out, qr/^J: storage state open formatted=0 records=1$/m, 'the external state image opened with its committed record');
	like($out, qr/^J: storage state recovered replayed=1 last=1$/m, 'the committed record replayed');
	like($out, qr/^J: storage append sequence=2$/m, 'a record appended');
	like($out, qr/^J: storage powercut replayed=2 discarded=61$/m, 'a simulated power cut kept the committed prefix and discarded the torn tail');
	like($out, qr/^J: storage done ok$/m, 'the storage boot check finished ok');
	unlike($out, qr/^J: storage boot FAIL/m, 'no storage boot check failed');
}

done_testing();

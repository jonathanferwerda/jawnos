# tests-for: kernel/crates/j-ahci/Cargo.toml kernel/crates/j-ahci/src/lib.rs kernel/Cargo.toml kernel/Cargo.lock docs/j-kernel.md
# covers:    Slice 8 host-testable SATA storage driver groundwork (job
#            00001447): the j-ahci driver model — AHCI host/port register
#            helpers, 20-byte Register H2D/D2H FIS, command header and
#            command-table/PRDT layout with 4 MiB boundary splitting,
#            Identify Device parsing, MockAhci and AhciDisk implementing the
#            j-block BlockDevice seam.

use strict;
use warnings;

use Cwd qw(abs_path);
use File::Temp qw(tempdir);
use FindBin;
use Test::More;
use File::Slurp qw(read_file);

my $root = abs_path("$FindBin::Bin/..");

# --- static contract ---------------------------------------------------------

my $manifest = read_file("$root/kernel/crates/j-ahci/Cargo.toml");
like($manifest, qr/^name = "j-ahci"$/m, 'the j-ahci crate exists');
like($manifest, qr/^j-block = \{ path = "\.\.\/j-block" \}$/m, 'j-ahci depends on the j-block seam');
my $workspace = read_file("$root/kernel/Cargo.toml");
like($workspace, qr/members = \["crates\/\*"\]/, 'the kernel workspace globs in the new crate');
my $lock = read_file("$root/kernel/Cargo.lock");
like($lock, qr/name = "j-ahci"\nversion = "0\.1\.0"/, 'the kernel lock records j-ahci');

my $lib = read_file("$root/kernel/crates/j-ahci/src/lib.rs");
like($lib, qr/^#!\[cfg_attr\(not\(test\), no_std\)\]$/m, 'j-ahci is no_std outside tests');
like($lib, qr/pub const HOST_CAP: u64 = 0x00;/, 'the host CAP offset is pinned');
like($lib, qr/pub const PORT_BASE: u64 = 0x100;/, 'the port register base is pinned');
like($lib, qr/pub const PORT_STRIDE: u64 = 0x80;/, 'and the port stride');
like($lib, qr/pub const PORT_CLB: u64 = 0x00;/, 'the port command list base offset exists');
like($lib, qr/pub const PORT_CMD: u64 = 0x18;/, 'the port command register offset exists');
like($lib, qr/pub const CMD_ST: u32 = 1 << 0;/, 'PxCMD ST is pinned');
like($lib, qr/pub const CMD_FRE: u32 = 1 << 4;/, 'PxCMD FRE is pinned');
like($lib, qr/pub const TFD_BSY: u8 = 1 << 7;/, 'the TFD busy bit is pinned');
like($lib, qr/pub const SIG_ATA: u32 = 0x0000_0101;/, 'the ATA port signature is pinned');
like($lib, qr/pub const FIS_REGISTER_H2D: u8 = 0x27;/, 'the Register H2D FIS type is pinned');
like($lib, qr/pub const FIS_REGISTER_D2H: u8 = 0x34;/, 'the Register D2H FIS type is pinned');
like($lib, qr/pub const ATA_READ_DMA_EXT: u8 = 0x25;/, 'READ DMA EXT is pinned');
like($lib, qr/pub const ATA_WRITE_DMA_EXT: u8 = 0x35;/, 'WRITE DMA EXT is pinned');
like($lib, qr/pub const ATA_FLUSH_CACHE_EXT: u8 = 0xEA;/, 'FLUSH CACHE EXT is pinned');
like($lib, qr/pub const ATA_IDENTIFY_DEVICE: u8 = 0xEC;/, 'IDENTIFY DEVICE is pinned');
like($lib, qr/pub const PRD_4MIB_BOUNDARY: u64 = 0x40_0000;/, 'the 4 MiB PRD boundary is pinned');
like($lib, qr/pub const COMMAND_TABLE_PRDT_OFFSET: usize = 0x80;/, 'the PRDT command-table offset is pinned');
like($lib, qr/pub fn parse_cap\(/, 'the CAP register is parsed');
like($lib, qr/pub fn port_base\(/, 'port register bases are computed');
like($lib, qr/pub fn port_running\(/, 'the port running condition is modelled');
like($lib, qr/pub fn port_device_present\(/, 'the SSTS device-present check exists');
like($lib, qr/pub fn tfd_ready\(/, 'and the task-file ready check');
like($lib, qr/pub struct H2dFis \{/, 'the Register H2D FIS is modelled');
like($lib, qr/pub struct D2hFis \{/, 'the Register D2H FIS is modelled');
like($lib, qr/pub fn read_dma_ext\(/, 'the READ DMA EXT FIS helper exists');
like($lib, qr/pub fn write_dma_ext\(/, 'the WRITE DMA EXT FIS helper exists');
like($lib, qr/pub fn identify_device\(/, 'the IDENTIFY DEVICE FIS helper exists');
like($lib, qr/pub fn flush_cache_ext\(/, 'the FLUSH CACHE EXT FIS helper exists');
like($lib, qr/pub struct CommandHeader \{/, 'the 32-byte command header is modelled');
like($lib, qr/pub struct Prd \{/, 'PRD entries are modelled');
like($lib, qr/pub fn build_prdt\(/, 'PRDT entries are built with boundary splitting');
like($lib, qr/pub fn parse_identify_device\(/, 'Identify Device is parsed');
like($lib, qr/pub fn build_identify_device\(/, 'and a fixture builder exists');
like($lib, qr/pub trait AhciTransport \{/, 'the transport seam exists');
like($lib, qr/pub struct MockAhci</, 'the mock AHCI controller exists');
like($lib, qr/pub struct AhciDisk</, 'the disk driver exists');
like($lib, qr/pub fn read_lba\(/, 'LBA reads exist');
like($lib, qr/pub fn write_lba\(/, 'LBA writes exist');
like($lib, qr/pub fn flush\(/, 'the flush exists');
like($lib, qr/impl<T: AhciTransport> BlockDevice for AhciDisk<T>/, 'the disk implements the j-block BlockDevice seam');
like($lib, qr/fn registers_ports_and_links/, 'the register/port host test is present');
like($lib, qr/fn h2d_fis_encodes_and_decodes_read_write_identify/, 'the H2D FIS host test is present');
like($lib, qr/fn d2h_fis_status_and_error_decoding/, 'the D2H FIS host test is present');
like($lib, qr/fn command_header_and_prdt_entries/, 'the command header/PRD host test is present');
like($lib, qr/fn prdt_splits_at_the_4mib_boundary_and_refuses_bad_input/, 'the PRDT boundary host test is present');
like($lib, qr/fn identify_device_parses_lba48_model_and_refuses_zero/, 'the Identify host test is present');
like($lib, qr/fn mock_disk_reads_writes_flushes_and_refuses_out_of_range/, 'the mock disk host test is present');
like($lib, qr/fn mock_rejects_unknown_commands_and_reports_device_errors/, 'the device-error host test is present');

my $doc = read_file("$root/docs/j-kernel.md");
like($doc, qr/kernel\/crates\/j-ahci/, 'the docs name the SATA/AHCI driver model');
like($doc, qr/SATA\/AHCI driver model \(job 00001447\)/, 'the Slice 8 status records the host-testable SATA/AHCI model built');
like($doc, qr/t\/2391-j-ahci-driver\.t/, 'and the AHCI test is named');
like($doc, qr/ks5 VM 104/, 'the kernel VM runs stay on ks5 VM 104');

# --- host tests -------------------------------------------------------------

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
	my $out = `'$cargo' test --offline --manifest-path '$root/kernel/Cargo.toml' -p j-ahci 2>&1`;
	is($? >> 8, 0, 'host tests pass for j-ahci') or diag($out);
	like($out, qr/test result: ok\. 8 passed; 0 failed/, 'the j-ahci host tests ran');
	like($out, qr/tests::h2d_fis_encodes_and_decodes_read_write_identify \.\.\. ok/, 'the H2D FIS test ran');
	like($out, qr/tests::prdt_splits_at_the_4mib_boundary_and_refuses_bad_input \.\.\. ok/, 'the PRDT boundary test ran');
	like($out, qr/tests::mock_disk_reads_writes_flushes_and_refuses_out_of_range \.\.\. ok/, 'the mock disk test ran');
}

done_testing();

# tests-for: kernel/crates/j-nvme/Cargo.toml kernel/crates/j-nvme/src/lib.rs kernel/Cargo.toml kernel/Cargo.lock docs/j-kernel.md
# covers:    Slice 8 host-testable storage driver groundwork (job 00001415):
#            the j-nvme driver model — 64-byte submission entries, 16-byte
#            completions with status/phase decoding, CAP/CC/CSTS/AQA and
#            doorbell offsets, the bounded submission/completion queue ring,
#            PRP transfer planning, Identify Controller/Namespace parsing,
#            Create I/O CQ/SQ admin commands, the mock controller transport
#            and the 512-byte/4096-byte BlockDevice implementation.

use strict;
use warnings;

use Cwd qw(abs_path);
use File::Temp qw(tempdir);
use FindBin;
use Test::More;
use File::Slurp qw(read_file);

my $root = abs_path("$FindBin::Bin/..");

# --- static contract ---------------------------------------------------------

my $manifest = read_file("$root/kernel/crates/j-nvme/Cargo.toml");
like($manifest, qr/^name = "j-nvme"$/m, 'the j-nvme crate exists');
like($manifest, qr/^j-block = \{ path = "\.\.\/j-block" \}$/m, 'j-nvme depends on the j-block seam');
my $workspace = read_file("$root/kernel/Cargo.toml");
like($workspace, qr/members = \["crates\/\*"\]/, 'the kernel workspace globs in the new crate');
my $lock = read_file("$root/kernel/Cargo.lock");
like($lock, qr/name = "j-nvme"\nversion = "0\.1\.0"/, 'the kernel lock records j-nvme');

my $lib = read_file("$root/kernel/crates/j-nvme/src/lib.rs");
like($lib, qr/^#!\[cfg_attr\(not\(test\), no_std\)\]$/m, 'j-nvme is no_std outside tests');
like($lib, qr/pub const SUBMISSION_ENTRY_SIZE: usize = 64;/, 'the 64-byte submission entry is pinned');
like($lib, qr/pub const COMPLETION_ENTRY_SIZE: usize = 16;/, 'the 16-byte completion entry is pinned');
like($lib, qr/pub struct NvmeCommand \{/, 'the submission queue entry is modelled');
like($lib, qr/pub struct NvmeCompletion \{/, 'the completion queue entry is modelled');
like($lib, qr/pub fn completion_status\(/, 'the status field encodes type and code');
like($lib, qr/pub fn status_result\(/, 'status maps onto the bounded error');
like($lib, qr/pub enum NvmeError \{/, 'a bounded NvmeError covers the refusals');
like($lib, qr/pub fn parse_cap\(/, 'the CAP register is parsed');
like($lib, qr/pub fn controller_config\(/, 'the CC register is encoded');
like($lib, qr/pub fn csts_ready\(/, 'CSTS ready is checked');
like($lib, qr/pubs?:? fn admin_queue_attributes\(|pub fn admin_queue_attributes\(/, 'the AQA register is encoded');
like($lib, qr/pub fn doorbell_offset\(/, 'the doorbell offsets are pinned');
like($lib, qr/pub fn plan_prp\(/, 'PRP transfers are planned');
like($lib, qr/pub enum Prp2 \{/, 'with the three PRP second-entry shapes');
like($lib, qr/pub struct QueueRing \{/, 'the bounded queue ring exists');
like($lib, qr/pub fn push_command\(/, 'submission pushes are bounded');
like($lib, qr/pub fn post_completion\(/, 'completion posts are bounded');
like($lib, qr/pub fn pop_completion\(/, 'and phase-tagged pops are modelled');
like($lib, qr/pub fn parse_identify_namespace\(/, 'Identify Namespace is parsed');
like($lib, qr/pub fn parse_identify_controller\(/, 'Identify Controller is parsed');
like($lib, qr/pub fn build_identify_namespace\(/, 'the identify fixtures exist');
like($lib, qr/pub fn build_identify_controller\(/, 'for controller and namespace');
like($lib, qr/pub enum NvmeQueue \{/, 'admin and I/O opcode spaces are separated');
like($lib, qr/pub trait NvmeTransport \{/, 'the transport seam exists');
like($lib, qr/pub struct MockNvme</, 'the mock NVMe controller exists');
like($lib, qr/pub struct NvmeDisk</, 'the disk driver exists');
like($lib, qr/pub fn create_io_queues\(/, 'I/O queue creation exists');
like($lib, qr/pub fn read_lba\(/, 'LBA reads exist');
like($lib, qr/pub fn write_lba\(/, 'LBA writes exist');
like($lib, qr/impl<T: NvmeTransport> BlockDevice for NvmeDisk<T>/, 'the disk implements the j-block BlockDevice seam');
like($lib, qr/read-modify-write|read_lba\(lba, slice\)/, '4096-byte LBAs read-modify-write 512-byte blocks');
like($lib, qr/fn command_encodes_and_decodes_all_fields/, 'the command encode/decode test is present');
like($lib, qr/fn completion_decodes_status_phase_and_sq_head/, 'the completion decode test is present');
like($lib, qr/fn controller_registers_and_config/, 'the register model test is present');
like($lib, qr/fn prp_plan_covers_one_two_and_many_pages/, 'the PRP plan test is present');
like($lib, qr/fn queue_ring_wraps_refuses_full_and_flips_phase/, 'the ring phase/full test is present');
like($lib, qr/fn identify_parses_controller_and_namespace/, 'the Identify parse test is present');
like($lib, qr/fn mock_disk_reads_and_writes_through_identify_and_block_device/, 'the 512-byte disk test is present');
like($lib, qr/fn disk_reads_and_writes_4096_byte_lbas_with_read_modify_write/, 'the 4096-byte disk test is present');
like($lib, qr/fn create_io_queues_bad_commands_and_range_refusals/, 'the queue/refusal test is present');
like($lib, qr/OP_IO_WRITE: u8 = 0x01;/, 'the NVMe Write opcode is pinned');
like($lib, qr/OP_IO_READ: u8 = 0x02;/, 'the NVMe Read opcode is pinned');
like($lib, qr/OP_ADMIN_IDENTIFY: u8 = 0x06;/, 'the Admin Identify opcode is pinned');

my $doc = read_file("$root/docs/j-kernel.md");
like($doc, qr/kernel\/crates\/j-nvme/, 'the docs name the NVMe driver model');
like($doc, qr/Slice 8[\s\S]*?NVMe[\s\S]*?host-testable/i, 'the Slice 8 status records the host-testable NVMe driver');
like($doc, qr/t\/2390-j-nvme-driver\.t/, 'and the NVMe test is named');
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
	my $out = `'$cargo' test --offline --manifest-path '$root/kernel/Cargo.toml' -p j-nvme 2>&1`;
	is($? >> 8, 0, 'host tests pass for j-nvme') or diag($out);
	like($out, qr/test result: ok\. 9 passed; 0 failed/, 'the j-nvme host tests ran');
	like($out, qr/tests::command_encodes_and_decodes_all_fields \.\.\. ok/, 'the command encode/decode test ran');
	like($out, qr/tests::queue_ring_wraps_refuses_full_and_flips_phase \.\.\. ok/, 'the queue ring test ran');
	like($out, qr/tests::disk_reads_and_writes_4096_byte_lbas_with_read_modify_write \.\.\. ok/, 'the 4096-byte disk test ran');
}

done_testing();

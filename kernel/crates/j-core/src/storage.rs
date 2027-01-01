//! J kernel storage integration (`docs/j-kernel.md` Slice 2).
//!
//! The slice-2 mechanisms live in their own host-testable crates: `j-block`
//! is the 512-byte block-device seam ([`j_block::BlockDevice`]), `j-fs` is
//! the read-only `JSEEDIMG` seed filesystem and `j-state` is the append-only
//! state-partition journal. This module is the kernel's storage path over
//! them:
//!
//! - [`mount_seed`] / [`read_seed_file`] verify and mount the read-only seed
//!   image and read its files;
//! - [`mount_state`] opens the writable state partition: an unformatted
//!   partition is formatted (the commit point is the superblock), an existing
//!   one is recovered and counted, discarding any uncommitted/torn tail;
//! - [`append_state`] commits one record, and [`recover_state_into`] replays
//!   the committed records and copies the last payload;
//! - [`selftest`] exercises the whole path in QEMU over in-memory devices,
//!   including a simulated power cut with a torn uncommitted tail.
use core::cell::UnsafeCell;
use core::fmt::Write;
use crate::serial;
use j_block::{BlockDevice, MemBlockDevice, BLOCK_SIZE};
use j_fs::{build_seed_image, FsError, SeedFs};
use j_state::{self, StateError};

/// A kernel storage failure: a seed-filesystem error, a journal error or a
/// short buffer. Bounded so the console can print it.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum StorageError {
	/// The seed filesystem refused the image or the read.
	Seed(FsError),
	/// The state journal refused the mount, append or recovery.
	State(StateError),
	/// The caller's buffer is too small for the file or record.
	BufferTooSmall,
}

impl From<FsError> for StorageError {
	fn from(error: FsError) -> StorageError {
		StorageError::Seed(error)
	}
}

impl From<StateError> for StorageError {
	fn from(error: StateError) -> StorageError {
		StorageError::State(error)
	}
}

impl From<StorageError> for &'static str {
	fn from(error: StorageError) -> &'static str {
		match error {
			StorageError::Seed(FsError::BadMagic) => "seed bad magic",
			StorageError::Seed(FsError::BadChecksum) => "seed bad checksum",
			StorageError::Seed(FsError::Missing) => "seed file missing",
			StorageError::Seed(FsError::TooSmall) => "seed too small",
			StorageError::Seed(FsError::OutOfRange) => "seed out of range",
			StorageError::Seed(FsError::NoSpace) => "seed no space",
			StorageError::Seed(_) => "seed error",
			StorageError::State(StateError::BadMagic) => "state bad magic",
			StorageError::State(StateError::BadChecksum) => "state bad checksum",
			StorageError::State(StateError::BadSequence) => "state bad sequence",
			StorageError::State(StateError::OutOfRange) => "state out of range",
			StorageError::State(StateError::TooLarge) => "state too large",
			StorageError::State(StateError::NoSpace) => "state no space",
			StorageError::State(StateError::Io) => "state io",
			StorageError::State(_) => "state error",
			StorageError::BufferTooSmall => "buffer too small",
		}
	}
}

/// A verified, read-only seed image.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct SeedSummary {
	/// Number of files in the seed directory.
	pub file_count: usize,
	/// First data block of the image.
	pub data_start: usize,
}

/// Parse and validate the read-only seed image (the boot filesystem).
pub fn mount_seed(image: &[u8]) -> Result<SeedSummary, StorageError> {
	let fs = SeedFs::parse(image)?;
	Ok(SeedSummary { file_count: fs.file_count(), data_start: fs.data_start() })
}

/// Read a seed file (checksum verified) into `out`, returning its length.
pub fn read_seed_file(image: &[u8], name: &str, out: &mut [u8]) -> Result<usize, StorageError> {
	let fs = SeedFs::parse(image)?;
	match fs.read_into(name, out) {
		Ok(length) => Ok(length),
		Err(FsError::BufferTooSmall) => Err(StorageError::BufferTooSmall),
		Err(error) => Err(StorageError::Seed(error)),
	}
}

/// An opened state partition after recovery.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct StateMount {
	/// True when the partition was unformatted and `mount_state` formatted it.
	pub formatted: bool,
	/// Committed records replayed by recovery.
	pub record_count: u64,
	/// Last committed sequence number.
	pub last_sequence: u64,
	/// Committed record blocks in the journal.
	pub committed_blocks: u64,
	/// Uncommitted/torn tail blocks recovery ignored.
	pub discarded_blocks: u64,
}

/// Open the state partition: format a blank partition (the superblock is the
/// commit point), recover an existing one and report the committed prefix.
pub fn mount_state(device: &mut dyn BlockDevice) -> Result<StateMount, StorageError> {
	let (formatted, header) = match j_state::header(device) {
		Ok(header) => (false, header),
		Err(StateError::BadMagic) => (true, j_state::format(device)?),
		Err(error) => return Err(error.into()),
	};
	let recovery = j_state::recover(device, |_, _| {})?;
	Ok(StateMount {
		formatted,
		record_count: recovery.header.record_count.max(header.record_count),
		last_sequence: recovery.header.last_sequence.max(header.last_sequence),
		committed_blocks: recovery.header.committed_blocks.max(header.committed_blocks),
		discarded_blocks: recovery.discarded_blocks,
	})
}

/// Append one committed record to the state partition, returning its sequence.
pub fn append_state(device: &mut dyn BlockDevice, payload: &[u8]) -> Result<u64, StorageError> {
	Ok(j_state::append(device, payload)?)
}

/// The result of replaying the committed state records.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct StateRecovery {
	/// Committed records replayed.
	pub replayed: u64,
	/// Uncommitted/torn tail blocks ignored.
	pub discarded_blocks: u64,
	/// Last record's sequence number.
	pub last_sequence: u64,
	/// Bytes copied into the caller's output buffer for the last record.
	pub last_payload_len: usize,
}

/// Replay the committed records and copy the last payload into `out`.
pub fn recover_state_into(device: &mut dyn BlockDevice, out: &mut [u8]) -> Result<StateRecovery, StorageError> {
	let mut last_sequence = 0u64;
	let mut last_payload_len = 0usize;
	let mut short = false;
	let recovery = j_state::recover(device, |sequence, payload| {
		last_sequence = sequence;
		if payload.len() <= out.len() {
			out[..payload.len()].copy_from_slice(payload);
			last_payload_len = payload.len();
		}
		else {
			last_payload_len = 0;
			short = true;
		}
	})?;
	if short {
		return Err(StorageError::BufferTooSmall);
	}
	Ok(StateRecovery {
		replayed: recovery.replayed,
		discarded_blocks: recovery.discarded_blocks,
		last_sequence,
		last_payload_len,
	})
}

/// QEMU fw_cfg I/O port: 16-bit big-endian selector.
pub const FW_CFG_SELECTOR_PORT: u16 = 0x510;
/// QEMU fw_cfg I/O port: data, auto-incrementing byte reads.
pub const FW_CFG_DATA_PORT: u16 = 0x511;
/// fw_cfg file directory selector (name `etc/file_dir` is 0x19).
pub const FW_CFG_FILE_DIR: u16 = 0x0019;
/// Size of one fw_cfg file directory entry: size(4) + select(2) + reserved(2) + name(56).
pub const FW_CFG_DIR_ENTRY_SIZE: usize = 64;
/// Largest fw_cfg file directory the kernel walks.
pub const FW_CFG_MAX_FILES: u32 = 64;
/// Largest seed or state image the QEMU boot check reads.
pub const BOOT_IMAGE_MAX: usize = 32_768;

fn fw_select(selector: u16) {
	unsafe {
		// The selector is a single 16-bit I/O write to port 0x510; the
		// directory and file fields themselves are big-endian.
		j_hal::x86::outw(FW_CFG_SELECTOR_PORT, selector);
	}
}

fn fw_read_byte() -> u8 {
	unsafe { j_hal::x86::inb(FW_CFG_DATA_PORT) }
}

fn fw_read_be16() -> u16 {
	((fw_read_byte() as u16) << 8) | fw_read_byte() as u16
}

fn fw_read_be32() -> u32 {
	((fw_read_byte() as u32) << 24)
		| ((fw_read_byte() as u32) << 16)
		| ((fw_read_byte() as u32) << 8)
		| fw_read_byte() as u32
}

fn fw_read_bytes(out: &mut [u8]) {
	for byte in out.iter_mut() {
		*byte = fw_read_byte();
	}
}

fn fw_name_matches(entry: &[u8], wanted: &[u8]) -> bool {
	let len = match entry.iter().position(|byte| *byte == 0) {
		Some(len) => len,
		None => entry.len(),
	};
	len == wanted.len() && &entry[..len] == wanted
}

/// Find a QEMU fw_cfg file by name, returning its `(selector, size)`. A
/// machine without fw_cfg reads all-ones and finds nothing.
pub fn fw_file(name: &str) -> Option<(u16, u32)> {
	let wanted = name.as_bytes();
	if wanted.is_empty() || wanted.len() >= FW_CFG_DIR_ENTRY_SIZE - 8 {
		return None;
	}
	fw_select(FW_CFG_FILE_DIR);
	let count = fw_read_be32();
	if count == 0 || count > FW_CFG_MAX_FILES {
		return None;
	}
	let mut index = 0;
	while index < count {
		let size = fw_read_be32();
		let select = fw_read_be16();
		let _reserved = fw_read_be16();
		let mut entry_name = [0u8; FW_CFG_DIR_ENTRY_SIZE - 8];
		fw_read_bytes(&mut entry_name);
		if fw_name_matches(&entry_name, wanted) {
			return Some((select, size));
		}
		index += 1;
	}
	None
}

/// Read a whole fw_cfg file into `out`, returning its length. Returns `None`
/// when the file is absent or larger than `out`.
pub fn fw_file_read(name: &str, out: &mut [u8]) -> Option<usize> {
	let (select, size) = fw_file(name)?;
	let size = size as usize;
	if size > out.len() {
		return None;
	}
	fw_select(select);
	fw_read_bytes(&mut out[..size]);
	Some(size)
}

struct BootBuffers(UnsafeCell<([u8; BOOT_IMAGE_MAX], [u8; BOOT_IMAGE_MAX])>);
unsafe impl Sync for BootBuffers {}

static BOOT_BUFFERS: BootBuffers = BootBuffers(UnsafeCell::new(([0u8; BOOT_IMAGE_MAX], [0u8; BOOT_IMAGE_MAX])));

/// Boot from the external seed and state images when QEMU supplies them
/// (`-fw_cfg name=opt/j/seed,file=...` and `opt/j/state`). Prints nothing when
/// the images are absent, so a plain boot is unchanged.
pub fn boot_if_present() {
	if fw_file("opt/j/seed").is_none() {
		return;
	}
	if let Err(why) = boot_check() {
		let _ = writeln!(serial::Console, "J: storage boot FAIL {}", why);
	}
}

/// Mount the fw_cfg seed image read-only, open the state partition from the
/// fw_cfg state image, append a committed record, simulate a power cut with a
/// torn uncommitted tail and prove recovery keeps the committed prefix.
pub fn boot_check() -> Result<(), &'static str> {
	let buffers = unsafe { &mut *BOOT_BUFFERS.0.get() };
	let seed: &mut [u8] = &mut buffers.0;
	let state: &mut [u8] = &mut buffers.1;
	let seed_len = fw_file_read("opt/j/seed", seed).ok_or("seed image absent or too large")?;
	let state_len = fw_file_read("opt/j/state", state).ok_or("state image absent or too large")?;
	if state_len == 0 || state_len % BLOCK_SIZE != 0 {
		return Err("state image not whole blocks");
	}
	let _ = writeln!(serial::Console, "J: storage boot");

	let summary = mount_seed(&seed[..seed_len]).map_err(selftest_err)?;
	let _ = writeln!(serial::Console, "J: storage seed mount files={}", summary.file_count);
	let fs = SeedFs::parse(&seed[..seed_len]).map_err(|error| selftest_err(StorageError::Seed(error)))?;
	let entry = fs.entry(0).map_err(|error| selftest_err(StorageError::Seed(error)))?;
	let name = entry.name;
	let mut file_out = [0u8; 64];
	let read = read_seed_file(&seed[..seed_len], name, &mut file_out).map_err(selftest_err)?;
	let _ = writeln!(serial::Console, "J: storage seed read {} len={}", name, read);

	let mut device = MemBlockDevice::new(&mut state[..state_len]).map_err(|_| "state device")?;
	let mount = mount_state(&mut device).map_err(selftest_err)?;
	let _ = writeln!(
		serial::Console,
		"J: storage state open formatted={} records={}",
		if mount.formatted { 1 } else { 0 },
		mount.record_count
	);
	if mount.record_count == 0 {
		return Err("state image has no committed record");
	}
	let mut payload = [0u8; 64];
	let recovered = recover_state_into(&mut device, &mut payload).map_err(selftest_err)?;
	let _ = writeln!(
		serial::Console,
		"J: storage state recovered replayed={} last={}",
		recovered.replayed,
		recovered.last_sequence
	);
	let seq = append_state(&mut device, b"boot record 2").map_err(selftest_err)?;
	let _ = writeln!(serial::Console, "J: storage append sequence={}", seq);

	let header = j_state::header(&mut device).map_err(|error| selftest_err(StorageError::State(error)))?;
	let torn_block = (1 + header.committed_blocks) as usize;
	if torn_block < device.block_count() {
		let mut torn = [0u8; BLOCK_SIZE];
		torn[0..4].copy_from_slice(b"JREC");
		torn[4] = 1;
		torn[8..16].copy_from_slice(&(seq + 1).to_le_bytes());
		device.write_block(torn_block, &torn).map_err(|_| "write torn tail")?;
	}
	let after = recover_state_into(&mut device, &mut payload).map_err(selftest_err)?;
	let _ = writeln!(
		serial::Console,
		"J: storage powercut replayed={} discarded={}",
		after.replayed,
		after.discarded_blocks
	);
	if after.replayed != header.record_count || after.last_sequence != seq {
		return Err("powercut lost committed state");
	}
	if torn_block < device.block_count() && after.discarded_blocks == 0 {
		return Err("torn tail not discarded");
	}
	let _ = writeln!(serial::Console, "J: storage done ok");
	Ok(())
}

struct SelftestBuffers(UnsafeCell<([u8; 2048], [u8; 2048])>);
unsafe impl Sync for SelftestBuffers {}

static SELFTEST_BUFFERS: SelftestBuffers = SelftestBuffers(UnsafeCell::new(([0u8; 2048], [0u8; 2048])));

fn selftest_err(error: StorageError) -> &'static str {
	error.into()
}

/// The Slice 2 storage selftest, run by `selftest::run_all` in QEMU: build and
/// mount a seed image read-only, read a file, format a blank state partition,
/// append two records, simulate a power cut with a torn uncommitted tail,
/// recover the committed prefix, re-open the partition without reformatting
/// and append a third record.
pub fn selftest() -> Result<(), &'static str> {
	let buffers = unsafe { &mut *SELFTEST_BUFFERS.0.get() };
	let seed: &mut [u8] = &mut buffers.0;
	let state: &mut [u8] = &mut buffers.1;

	// Read-only seed filesystem: build, mount, read "kernel" and refuse a
	// missing file and a truncated image.
	let kernel: &[u8] = b"J kernel seed payload";
	let config: &[u8] = b"console=com1";
	let used = build_seed_image(seed, &[("kernel", kernel), ("config", config)]).map_err(|_| "seed build")?;
	if used == 0 || used > seed.len() {
		return Err("seed used");
	}
	let summary = mount_seed(&seed[..used]).map_err(selftest_err)?;
	if summary.file_count != 2 || summary.data_start < 2 {
		return Err("seed summary");
	}
	let mut out = [0u8; 64];
	let length = read_seed_file(&seed[..used], "kernel", &mut out).map_err(selftest_err)?;
	if length != kernel.len() || &out[..length] != kernel {
		return Err("seed content");
	}
	if read_seed_file(&seed[..used], "config", &mut out).map_err(selftest_err)? != config.len() {
		return Err("seed config length");
	}
	if read_seed_file(&seed[..used], "missing", &mut out).is_ok() {
		return Err("seed missing accepted");
	}
	if mount_seed(&seed[..32]).is_ok() {
		return Err("truncated seed accepted");
	}
	// A checksum-corrupted seed file is refused (the "config" data starts after
	// the 1-block "kernel" data at data_start + 1).
	let corrupt_at = (summary.data_start + 1) * BLOCK_SIZE;
	let saved = seed[corrupt_at];
	seed[corrupt_at] ^= 0xFF;
	if read_seed_file(&seed[..used], "config", &mut out).is_ok() {
		return Err("corrupt seed accepted");
	}
	seed[corrupt_at] = saved;

	// State partition: a blank partition is formatted at its superblock.
	for byte in state.iter_mut() {
		*byte = 0;
	}
	let mut device = MemBlockDevice::new(&mut state[..]).map_err(|_| "state device")?;
	let first = mount_state(&mut device).map_err(selftest_err)?;
	if !first.formatted || first.record_count != 0 || first.last_sequence != 0 {
		return Err("blank state mount");
	}
	if append_state(&mut device, b"boot record 1").map_err(selftest_err)? != 1 {
		return Err("append sequence 1");
	}
	if append_state(&mut device, b"boot record 2").map_err(selftest_err)? != 2 {
		return Err("append sequence 2");
	}
	// Simulated power cut: a torn, uncommitted record block past the committed
	// region (block 0 superblock, blocks 1..2 committed, block 3 is the tail).
	let mut torn = [0u8; BLOCK_SIZE];
	torn[0..4].copy_from_slice(b"JREC");
	torn[4] = 1;
	torn[8..16].copy_from_slice(&3u64.to_le_bytes());
	device.write_block(3, &torn).map_err(|_| "write torn tail")?;
	let recovery = recover_state_into(&mut device, &mut out).map_err(selftest_err)?;
	if recovery.replayed != 2 || recovery.last_sequence != 2 {
		return Err("recovery replay");
	}
	if recovery.discarded_blocks != 1 {
		return Err("torn tail not discarded");
	}
	if &out[..recovery.last_payload_len] != b"boot record 2" {
		return Err("recovery content");
	}
	// Re-open the partition: it is not reformatted and still has the committed
	// prefix; a third record appends and recovers on top of it.
	let reopened = mount_state(&mut device).map_err(selftest_err)?;
	if reopened.formatted || reopened.record_count != 2 || reopened.last_sequence != 2 || reopened.discarded_blocks != 1 {
		return Err("state reopen counts");
	}
	if append_state(&mut device, b"boot record 3").map_err(selftest_err)? != 3 {
		return Err("append sequence 3");
	}
	let recovery3 = recover_state_into(&mut device, &mut out).map_err(selftest_err)?;
	if recovery3.replayed != 3 || recovery3.last_sequence != 3 {
		return Err("recovery after append");
	}
	if &out[..recovery3.last_payload_len] != b"boot record 3" {
		return Err("recovery 3 content");
	}
	Ok(())
}

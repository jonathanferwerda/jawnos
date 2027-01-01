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

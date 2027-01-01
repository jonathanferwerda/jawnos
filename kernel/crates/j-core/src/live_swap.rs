//! Live core swap state transfer (hot reload H3).
//!
//! Kernel A captures the state the new core needs in a fixed-layout
//! [`SwapState`] block placed in reserved frames and handed to the warm entry
//! through `WarmParams::state_ptr`. The block carries the swap magic/version,
//! the state-layout ABI, the staged build id, the handoff block pointer and
//! length, the state-partition descriptor, the capability table total, the
//! scheduler thread totals and the scheduler-ready flag, sealed with an
//! FNV-1a 32 checksum over the first 104 bytes (the warm entry recomputes the
//! same checksum before printing `J: warm state ...`).
use crate::handoff_boot::STATE_LAYOUT_ABI;
use crate::sched::ThreadState;
use core::ptr;

/// Swap state magic bytes (`"JSWAP1\0\0"`).
pub const SWAP_MAGIC: [u8; 8] = *b"JSWAP1\0\0";
/// Swap state magic as the little-endian u64 the warm entry compares.
pub const SWAP_MAGIC_U64: u64 = 0x0000_3150_4157_534A;
/// Swap state format version.
pub const SWAP_VERSION: u64 = 1;
/// 64-bit words in the block.
pub const SWAP_WORDS: usize = 14;
/// Swap state bytes.
pub const SWAP_SIZE: usize = SWAP_WORDS * 8;
/// Byte length covered by the checksum (everything before the checksum word).
pub const SWAP_CHECKSUM_LEN: usize = 13 * 8;
/// Offset of the checksum word.
pub const SWAP_CHECKSUM_OFFSET: usize = SWAP_CHECKSUM_LEN;

/// FNV-1a 32-bit checksum (same function as j-handoff and the warm entry).
pub fn fnv1a32(bytes: &[u8]) -> u32 {
	let mut hash: u32 = 2_166_136_261;
	for byte in bytes {
		hash ^= *byte as u32;
		hash = hash.wrapping_mul(16_777_619);
	}
	hash
}

/// The state block handed from kernel A to the new core.
#[repr(C)]
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct SwapState {
	/// Magic (`SWAP_MAGIC_U64`).
	pub magic: u64,
	/// Format version.
	pub version: u64,
	/// State-layout ABI the transferred state was laid out for.
	pub state_layout_abi: u64,
	/// Build id of the staged kernel image.
	pub build_id: u64,
	/// Physical pointer to the encoded `j-handoff` block.
	pub handoff_ptr: u64,
	/// Length of the handoff block in bytes.
	pub handoff_len: u64,
	/// State-partition slot (A=0, B=1).
	pub state_slot: u64,
	/// State-partition block count.
	pub state_block_count: u64,
	/// State journal id.
	pub state_journal_id: u64,
	/// Total live capability handles across every process.
	pub caps_total: u64,
	/// Scheduler threads in use.
	pub threads_total: u64,
	/// Scheduler threads Ready or Running.
	pub threads_ready: u64,
	/// Scheduler state is ready to resume (1).
	pub scheduler_ready: u64,
	/// FNV-1a 32 checksum of bytes `0..104` stored as a u64.
	pub checksum: u64,
}

impl SwapState {
	fn computed_checksum(&self) -> u32 {
		let bytes = unsafe {
			core::slice::from_raw_parts(self as *const SwapState as *const u8, SWAP_CHECKSUM_LEN)
		};
		fnv1a32(bytes)
	}
}

/// Snapshot the live kernel state into a sealed [`SwapState`].
pub fn build(
	build_id: u64,
	handoff_ptr: u64,
	handoff_len: u64,
	state_slot: u64,
	state_block_count: u64,
	state_journal_id: u64,
) -> SwapState {
	let ipc = crate::ring3::ipc();
	let mut caps_total = 0u64;
	let mut pid = 0usize;
	while pid < crate::ipc::MAX_PROCESSES {
		caps_total = caps_total.saturating_add(ipc.capability_count(pid) as u64);
		pid += 1;
	}
	let sched = crate::sched::sched();
	let mut threads_total = 0u64;
	let mut threads_ready = 0u64;
	for thread in sched.threads.iter() {
		if thread.state == ThreadState::Empty {
			continue;
		}
		threads_total = threads_total.saturating_add(1);
		if matches!(thread.state, ThreadState::Ready | ThreadState::Running) {
			threads_ready = threads_ready.saturating_add(1);
		}
	}
	let mut state = SwapState {
		magic: SWAP_MAGIC_U64,
		version: SWAP_VERSION,
		state_layout_abi: STATE_LAYOUT_ABI as u64,
		build_id,
		handoff_ptr,
		handoff_len,
		state_slot,
		state_block_count,
		state_journal_id,
		caps_total,
		threads_total,
		threads_ready,
		scheduler_ready: 1,
		checksum: 0,
	};
	let checksum = state.computed_checksum() as u64;
	state.checksum = checksum;
	state
}

/// Copy a sealed state block into a reserved frame (identity-mapped).
pub unsafe fn write_to(ptr: *mut u8, state: &SwapState) {
	ptr::write_volatile(ptr as *mut SwapState, *state);
}

/// Read and validate a state block from memory; refuses a bad magic, version
/// or ABI, or a checksum mismatch. Never panics on malformed bytes.
pub fn read_from(ptr: *const u8) -> Option<SwapState> {
	let mut state: SwapState = unsafe { core::mem::zeroed() };
	unsafe {
		ptr::copy_nonoverlapping(ptr, &mut state as *mut SwapState as *mut u8, SWAP_SIZE);
	}
	if state.magic != SWAP_MAGIC_U64
		|| state.version != SWAP_VERSION
		|| state.state_layout_abi != STATE_LAYOUT_ABI as u64
	{
		return None;
	}
	if state.checksum != state.computed_checksum() as u64 {
		return None;
	}
	Some(state)
}

/// Validate a state block held in a caller buffer.
pub fn verify_bytes(bytes: &[u8]) -> Option<SwapState> {
	if bytes.len() < SWAP_SIZE {
		return None;
	}
	let mut copy = [0u8; SWAP_SIZE];
	copy.copy_from_slice(&bytes[..SWAP_SIZE]);
	read_from(copy.as_ptr())
}

//! Privileged service reconnect for warm/live handoff (hot reload H4).
//!
//! Kernel A keeps a bounded table of the privileged userspace services the
//! house runs (`jawnql-state`, `jawnql-service`, `media-router`, `display`,
//! `compositor`, `driver-blk`, `driver-net`, `driver-input`). On a handoff the
//! table records which services still hold a live capability endpoint in the
//! kernel's IPC table (`STATE_RECONNECTED`: the endpoint handle travels in the
//! handoff so the service re-establishes it without a cold restart) and which
//! do not (`STATE_RESTARTED`: the handle is cleared and the new core restarts
//! the service). The sealed [`ServiceBlock`] is passed to the warm entry in
//! `WarmParams::services_ptr`: magic `JSVC1\0\0\0`, version, state-layout ABI,
//! count, reconnected/restarted totals, one fixed 40-byte entry per service
//! and an FNV-1a 32 checksum over the first 368 bytes.
use core::ptr;

use crate::handoff_boot::STATE_LAYOUT_ABI;
use crate::ipc::{Ipc, MAX_PROCESSES};

/// Block magic bytes.
pub const SERVICE_MAGIC: [u8; 8] = *b"JSVC1\0\0\0";
/// Block magic as the little-endian u64 the warm entry compares.
pub const SERVICE_MAGIC_U64: u64 = 0x0000_0031_4356_534A;
/// Block format version.
pub const SERVICE_VERSION: u64 = 1;
/// Privileged services the table describes.
pub const MAX_SERVICES: usize = 8;
/// Padded service-name bytes in one entry.
pub const NAME_LEN: usize = 16;
/// Bytes in one serialized entry (name + pid + handle + state).
pub const ENTRY_BYTES: usize = NAME_LEN + 24;
/// Byte offset of the checksum word in [`ServiceBlock`].
pub const SERVICE_BLOCK_CHECKSUM_OFFSET: usize = 48 + MAX_SERVICES * ENTRY_BYTES;
/// Bytes in [`ServiceBlock`].
pub const SERVICE_BLOCK_SIZE: usize = SERVICE_BLOCK_CHECKSUM_OFFSET + 8;

/// Service state: its capability endpoint is still live in the IPC table.
pub const STATE_RECONNECTED: u64 = 1;
/// Service state: no live endpoint; the new core restarts the service.
pub const STATE_RESTARTED: u64 = 2;
/// Handle value meaning "no endpoint bound" (capability slot 0 is valid).
pub const NO_HANDLE: u64 = u64::MAX;

/// The known privileged services, in table order.
pub const KNOWN_SERVICES: [&str; MAX_SERVICES] = [
	"jawnql-state",
	"jawnql-service",
	"media-router",
	"display",
	"compositor",
	"driver-blk",
	"driver-net",
	"driver-input",
];

/// One service row in the handoff block.
#[repr(C)]
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct ServiceEntry {
	/// Zero-padded ASCII service name.
	pub name: [u8; NAME_LEN],
	/// Owning process id (0 when no endpoint was ever bound).
	pub pid: u64,
	/// Live capability endpoint handle (0 when restarted).
	pub handle: u64,
	/// `STATE_RECONNECTED` or `STATE_RESTARTED`.
	pub state: u64,
}

impl ServiceEntry {
	const EMPTY: ServiceEntry = ServiceEntry {
		name: [0; NAME_LEN],
		pid: 0,
		handle: 0,
		state: STATE_RESTARTED,
	};
}

/// The sealed services block handed to the new core.
#[repr(C)]
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct ServiceBlock {
	/// Magic (`SERVICE_MAGIC_U64`).
	pub magic: u64,
	/// Format version.
	pub version: u64,
	/// State-layout ABI.
	pub state_layout_abi: u64,
	/// Number of described services (`MAX_SERVICES`).
	pub count: u64,
	/// Services whose endpoint survived the handoff.
	pub reconnected: u64,
	/// Services the new core must restart.
	pub restarted: u64,
	/// Service rows.
	pub entries: [ServiceEntry; MAX_SERVICES],
	/// FNV-1a 32 checksum of bytes `0..368` stored as a u64.
	pub checksum: u64,
}

fn name_bytes(name: &str) -> [u8; NAME_LEN] {
	let mut out = [0u8; NAME_LEN];
	let mut i = 0usize;
	for byte in name.bytes() {
		if i >= NAME_LEN {
			break;
		}
		out[i] = byte;
		i += 1;
	}
	out
}

fn checksum_of(block: &ServiceBlock) -> u32 {
	let bytes = unsafe {
		core::slice::from_raw_parts(
			block as *const ServiceBlock as *const u8,
			SERVICE_BLOCK_CHECKSUM_OFFSET,
		)
	};
	crate::live_swap::fnv1a32(bytes)
}

/// Whether service `pid`'s endpoint `handle` is still live in `ipc`.
pub fn endpoint_live(ipc: &Ipc, pid: u64, handle: u64) -> bool {
	if pid == 0 || pid >= MAX_PROCESSES as u64 || handle == NO_HANDLE || handle > u32::MAX as u64 {
		return false;
	}
	ipc.rights_of(pid as usize, handle as u32).is_some()
}

/// Build the block from a per-service `(pid, handle)` boot list and the live
/// IPC table: a live endpoint is kept and the service is reconnected; a dead
/// one is cleared and the service is restarted.
pub fn build_with(ipc: &Ipc, boot: &[(u64, u64); MAX_SERVICES]) -> ServiceBlock {
	let mut entries = [ServiceEntry::EMPTY; MAX_SERVICES];
	let mut reconnected = 0u64;
	let mut restarted = 0u64;
	let mut i = 0usize;
	while i < MAX_SERVICES {
		let (pid, handle) = boot[i];
		let live = endpoint_live(ipc, pid, handle);
		if live {
			reconnected = reconnected.saturating_add(1);
		}
		else {
			restarted = restarted.saturating_add(1);
		}
		entries[i] = ServiceEntry {
			name: name_bytes(KNOWN_SERVICES[i]),
			pid,
			handle: if live { handle } else { NO_HANDLE },
			state: if live {
				STATE_RECONNECTED
			}
			else {
				STATE_RESTARTED
			},
		};
		i += 1;
	}
	let mut block = ServiceBlock {
		magic: SERVICE_MAGIC_U64,
		version: SERVICE_VERSION,
		state_layout_abi: STATE_LAYOUT_ABI as u64,
		count: MAX_SERVICES as u64,
		reconnected,
		restarted,
		entries,
		checksum: 0,
	};
	let checksum = checksum_of(&block) as u64;
	block.checksum = checksum;
	block
}

/// Prepare the services block for a handoff: the kernel bootstraps the two
/// stateful privileged endpoints (`jawnql-state` on pid 1, `media-router` on
/// pid 2) in the live IPC table, then reconnects every service whose endpoint
/// is live so the new core keeps those endpoints instead of cold-restarting
/// them; the remaining known services are marked restarted.
pub fn prepare_handoff() -> ServiceBlock {
	let ipc = crate::ring3::ipc();
	let mut boot = [(0u64, NO_HANDLE); MAX_SERVICES];
	if let Ok((_, handle)) = ipc.create_endpoint(1) {
		boot[0] = (1, handle as u64);
	}
	if let Ok((_, handle)) = ipc.create_endpoint(2) {
		boot[2] = (2, handle as u64);
	}
	build_with(ipc, &boot)
}

/// Copy a sealed block into a reserved frame (identity-mapped).
pub unsafe fn write_block(ptr: *mut u8, block: &ServiceBlock) {
	ptr::write_volatile(ptr as *mut ServiceBlock, *block);
}

/// Read and validate a services block from memory; refuses a bad magic,
/// version, ABI, count, totals or checksum. Never panics on malformed bytes.
pub fn read_block(ptr: *const u8) -> Option<ServiceBlock> {
	let mut block: ServiceBlock = unsafe { core::mem::zeroed() };
	unsafe {
		ptr::copy_nonoverlapping(
			ptr,
			&mut block as *mut ServiceBlock as *mut u8,
			SERVICE_BLOCK_SIZE,
		);
	}
	if block.magic != SERVICE_MAGIC_U64
		|| block.version != SERVICE_VERSION
		|| block.state_layout_abi != STATE_LAYOUT_ABI as u64
		|| block.count != MAX_SERVICES as u64
	{
		return None;
	}
	if block.reconnected.saturating_add(block.restarted) != block.count {
		return None;
	}
	if block.checksum != checksum_of(&block) as u64 {
		return None;
	}
	Some(block)
}

/// Validate a services block held in a caller buffer.
pub fn verify_bytes(bytes: &[u8]) -> Option<ServiceBlock> {
	if bytes.len() < SERVICE_BLOCK_SIZE {
		return None;
	}
	let mut copy = [0u8; SERVICE_BLOCK_SIZE];
	copy.copy_from_slice(&bytes[..SERVICE_BLOCK_SIZE]);
	read_block(copy.as_ptr())
}

/// Pure services checks run by `selftest::run_all`.
pub fn selftest() -> Result<(), &'static str> {
	let mut ipc = Ipc::new();
	let (_, h1) = ipc.create_endpoint(1).map_err(|_| "svc endpoint 1")?;
	let (_, h2) = ipc.create_endpoint(2).map_err(|_| "svc endpoint 2")?;
	let mut boot = [(0u64, NO_HANDLE); MAX_SERVICES];
	boot[0] = (1, h1 as u64);
	boot[2] = (2, h2 as u64);
	let block = build_with(&ipc, &boot);
	if block.magic != SERVICE_MAGIC_U64
		|| block.version != SERVICE_VERSION
		|| block.count != MAX_SERVICES as u64
	{
		return Err("services header");
	}
	if block.reconnected != 2 || block.restarted != (MAX_SERVICES as u64 - 2) {
		return Err("services reconnect counts");
	}
	if block.entries[0].state != STATE_RECONNECTED || block.entries[0].handle != h1 as u64 {
		return Err("services live endpoint kept");
	}
	if block.entries[2].state != STATE_RECONNECTED || block.entries[2].handle != h2 as u64 {
		return Err("services second live endpoint");
	}
	if block.entries[1].state != STATE_RESTARTED || block.entries[1].handle != NO_HANDLE {
		return Err("services absent endpoint restarted");
	}
	if block.entries[0].name[..12] != *b"jawnql-state" {
		return Err("services name");
	}
	let mut bytes = [0u8; SERVICE_BLOCK_SIZE];
	unsafe {
		ptr::copy_nonoverlapping(
			&block as *const ServiceBlock as *const u8,
			bytes.as_mut_ptr(),
			SERVICE_BLOCK_SIZE,
		);
	}
	if read_block(bytes.as_ptr()) != Some(block) || verify_bytes(&bytes).is_none() {
		return Err("services block round trip");
	}
	bytes[8] ^= 0x01;
	if verify_bytes(&bytes).is_some() {
		return Err("corrupt services block accepted");
	}
	// A closed endpoint means the service is restarted and its handle cleared.
	ipc.close(1, h1 as u32).map_err(|_| "svc close")?;
	let after = build_with(&ipc, &boot);
	if after.reconnected != 1 || after.restarted != (MAX_SERVICES as u64 - 1) {
		return Err("services restart counts");
	}
	if after.entries[0].state != STATE_RESTARTED || after.entries[0].handle != NO_HANDLE {
		return Err("services dead endpoint restarted");
	}
	if after.entries[2].state != STATE_RECONNECTED {
		return Err("services surviving endpoint kept");
	}
	Ok(())
}

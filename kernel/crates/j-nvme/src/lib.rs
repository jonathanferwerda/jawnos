//! J NVMe driver model (`docs/j-kernel.md` Slice 8, job 00001415).
//!
//! The host-testable NVMe protocol driver over a [`NvmeTransport`] seam: the
//! 64-byte submission queue entry and 16-byte completion queue entry, the
//! controller register model (CAP/CC/CSTS/AQA and the doorbell offsets), the
//! bounded submission/completion queue ring with its phase tag, PRP transfer
//! planning, Identify Controller/Namespace parsing, admin queue-creation
//! commands and 512-byte/4096-byte LBA reads and writes behind a
//! [`NvmeDisk`] that implements [`j_block::BlockDevice`]. No_std,
//! allocation-free and no MMIO: the kernel's HAL supplies the real transport
//! and host tests use [`MockNvme`].
#![cfg_attr(not(test), no_std)]

use j_block::{BlockDevice, BlockError, BLOCK_SIZE};

/// Size of one submission queue entry in bytes.
pub const SUBMISSION_ENTRY_SIZE: usize = 64;
/// Size of one completion queue entry in bytes.
pub const COMPLETION_ENTRY_SIZE: usize = 16;
/// Byte size of one Identify Controller or Identify Namespace buffer.
pub const IDENTIFY_SIZE: usize = 4096;
/// Largest queue depth the ring model accepts.
pub const QUEUE_MAX_DEPTH: u16 = 256;

/// Admin command: Delete I/O Submission Queue.
pub const OP_ADMIN_DELETE_IO_SQ: u8 = 0x00;
/// Admin command: Create I/O Submission Queue.
pub const OP_ADMIN_CREATE_IO_SQ: u8 = 0x01;
/// Admin command: Delete I/O Completion Queue.
pub const OP_ADMIN_DELETE_IO_CQ: u8 = 0x04;
/// Admin command: Create I/O Completion Queue.
pub const OP_ADMIN_CREATE_IO_CQ: u8 = 0x05;
/// Admin command: Identify.
pub const OP_ADMIN_IDENTIFY: u8 = 0x06;
/// NVM command: Read.
pub const OP_IO_READ: u8 = 0x02;
/// NVM command: Write.
pub const OP_IO_WRITE: u8 = 0x01;

/// Identify CNS value: the namespace data structure.
pub const CNS_NAMESPACE: u8 = 0x00;
/// Identify CNS value: the controller data structure.
pub const CNS_CONTROLLER: u8 = 0x01;

/// Completion status: success.
pub const STATUS_SUCCESS: u16 = 0;
/// Generic status code: invalid command opcode.
pub const SC_INVALID_OPCODE: u8 = 0x01;
/// Generic status code: invalid field in command.
pub const SC_INVALID_FIELD: u8 = 0x02;
/// Generic status code: internal error.
pub const SC_INTERNAL: u8 = 0x06;
/// Generic status code: LBA out of range.
pub const SC_LBA_RANGE: u8 = 0x80;

/// Controller register offsets (NVMe over PCIe).
pub const REG_CAP: u64 = 0x00;
/// Controller configuration register.
pub const REG_CC: u64 = 0x14;
/// Controller status register.
pub const REG_CSTS: u64 = 0x1C;
/// Admin queue attributes register.
pub const REG_AQA: u64 = 0x24;
/// Admin submission queue base address.
pub const REG_ASQ: u64 = 0x28;
/// Admin completion queue base address.
pub const REG_ACQ: u64 = 0x30;
/// First controller doorbell (SQ 0 tail).
pub const DOORBELL_BASE: u64 = 0x1000;

/// The fixed 64-byte NVMe submission queue entry.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct NvmeCommand {
	/// Opcode (byte 0).
	pub opcode: u8,
	/// Command flags (byte 1).
	pub flags: u8,
	/// Command identifier (bytes 2..4).
	pub cid: u16,
	/// Namespace identifier (bytes 4..8).
	pub nsid: u32,
	/// Metadata pointer (bytes 16..24).
	pub mptr: u64,
	/// First PRP entry (bytes 24..32).
	pub prp1: u64,
	/// Second PRP entry (bytes 32..40).
	pub prp2: u64,
	/// Command dword 10.
	pub cdw10: u32,
	/// Command dword 11.
	pub cdw11: u32,
	/// Command dword 12.
	pub cdw12: u32,
	/// Command dword 13.
	pub cdw13: u32,
	/// Command dword 14.
	pub cdw14: u32,
	/// Command dword 15.
	pub cdw15: u32,
}

const EMPTY_COMMAND: NvmeCommand = NvmeCommand {
	opcode: 0,
	flags: 0,
	cid: 0,
	nsid: 0,
	mptr: 0,
	prp1: 0,
	prp2: 0,
	cdw10: 0,
	cdw11: 0,
	cdw12: 0,
	cdw13: 0,
	cdw14: 0,
	cdw15: 0,
};

fn put_u16(out: &mut [u8], offset: usize, value: u16) {
	out[offset..offset + 2].copy_from_slice(&value.to_le_bytes());
}

fn put_u32(out: &mut [u8], offset: usize, value: u32) {
	out[offset..offset + 4].copy_from_slice(&value.to_le_bytes());
}

fn put_u64(out: &mut [u8], offset: usize, value: u64) {
	out[offset..offset + 8].copy_from_slice(&value.to_le_bytes());
}

fn get_u16(buf: &[u8], offset: usize) -> u16 {
	u16::from_le_bytes([buf[offset], buf[offset + 1]])
}

fn get_u32(buf: &[u8], offset: usize) -> u32 {
	u32::from_le_bytes([buf[offset], buf[offset + 1], buf[offset + 2], buf[offset + 3]])
}

fn get_u64(buf: &[u8], offset: usize) -> u64 {
	u64::from_le_bytes([
		buf[offset],
		buf[offset + 1],
		buf[offset + 2],
		buf[offset + 3],
		buf[offset + 4],
		buf[offset + 5],
		buf[offset + 6],
		buf[offset + 7],
	])
}

impl NvmeCommand {
	/// A zeroed command for `opcode` with `cid`.
	pub fn new(opcode: u8, cid: u16) -> NvmeCommand {
		let mut command = EMPTY_COMMAND;
		command.opcode = opcode;
		command.cid = cid;
		command
	}

	/// Set the namespace identifier.
	pub fn with_nsid(mut self, nsid: u32) -> NvmeCommand {
		self.nsid = nsid;
		self
	}

	/// Encode the entry into its fixed 64-byte buffer.
	pub fn encode(&self, out: &mut [u8; SUBMISSION_ENTRY_SIZE]) {
		for byte in out.iter_mut() {
			*byte = 0;
		}
		out[0] = self.opcode;
		out[1] = self.flags;
		put_u16(out, 2, self.cid);
		put_u32(out, 4, self.nsid);
		put_u64(out, 16, self.mptr);
		put_u64(out, 24, self.prp1);
		put_u64(out, 32, self.prp2);
		put_u32(out, 40, self.cdw10);
		put_u32(out, 44, self.cdw11);
		put_u32(out, 48, self.cdw12);
		put_u32(out, 52, self.cdw13);
		put_u32(out, 56, self.cdw14);
		put_u32(out, 60, self.cdw15);
	}

	/// Decode an entry from its fixed 64-byte buffer.
	pub fn decode(buf: &[u8; SUBMISSION_ENTRY_SIZE]) -> NvmeCommand {
		NvmeCommand {
			opcode: buf[0],
			flags: buf[1],
			cid: get_u16(buf, 2),
			nsid: get_u32(buf, 4),
			mptr: get_u64(buf, 16),
			prp1: get_u64(buf, 24),
			prp2: get_u64(buf, 32),
			cdw10: get_u32(buf, 40),
			cdw11: get_u32(buf, 44),
			cdw12: get_u32(buf, 48),
			cdw13: get_u32(buf, 52),
			cdw14: get_u32(buf, 56),
			cdw15: get_u32(buf, 60),
		}
	}

	/// Admin Identify: `cns` selects the controller (1) or namespace (0).
	pub fn admin_identify(cid: u16, cns: u8, prp1: u64) -> NvmeCommand {
		let mut command = NvmeCommand::new(OP_ADMIN_IDENTIFY, cid);
		command.prp1 = prp1;
		command.cdw10 = cns as u32;
		command
	}

	/// Admin Create I/O Completion Queue for `depth` entries (2..=256).
	pub fn admin_create_io_cq(cid: u16, qid: u16, depth: u16, prp1: u64, vector: u16) -> NvmeCommand {
		let mut command = NvmeCommand::new(OP_ADMIN_CREATE_IO_CQ, cid);
		command.prp1 = prp1;
		command.cdw10 = ((depth.saturating_sub(1) as u32) << 16) | qid as u32;
		command.cdw11 = ((vector as u32) << 16) | 0x3;
		command
	}

	/// Admin Create I/O Submission Queue for `depth` entries, bound to `cqid`.
	pub fn admin_create_io_sq(
		cid: u16,
		qid: u16,
		depth: u16,
		prp1: u64,
		cqid: u16,
		priority: u8,
	) -> NvmeCommand {
		let mut command = NvmeCommand::new(OP_ADMIN_CREATE_IO_SQ, cid);
		command.prp1 = prp1;
		command.cdw10 = ((depth.saturating_sub(1) as u32) << 16) | qid as u32;
		command.cdw11 = ((cqid as u32) << 16) | (((priority & 0x3) as u32) << 1) | 0x1;
		command
	}

	/// NVM Read of `blocks` logical blocks starting at `slba`.
	pub fn io_read(nsid: u32, cid: u16, slba: u64, blocks: u16, prp1: u64, prp2: u64) -> NvmeCommand {
		NvmeCommand::io(OP_IO_READ, nsid, cid, slba, blocks, prp1, prp2)
	}

	/// NVM Write of `blocks` logical blocks starting at `slba`.
	pub fn io_write(nsid: u32, cid: u16, slba: u64, blocks: u16, prp1: u64, prp2: u64) -> NvmeCommand {
		NvmeCommand::io(OP_IO_WRITE, nsid, cid, slba, blocks, prp1, prp2)
	}

	fn io(opcode: u8, nsid: u32, cid: u16, slba: u64, blocks: u16, prp1: u64, prp2: u64) -> NvmeCommand {
		let mut command = NvmeCommand::new(opcode, cid).with_nsid(nsid);
		command.prp1 = prp1;
		command.prp2 = prp2;
		command.cdw10 = (slba & 0xFFFF_FFFF) as u32;
		command.cdw11 = (slba >> 32) as u32;
		command.cdw12 = blocks.saturating_sub(1) as u32;
		command
	}

	/// The starting LBA of a read/write command.
	pub fn slba(&self) -> u64 {
		(self.cdw10 as u64) | ((self.cdw11 as u64) << 32)
	}

	/// The block count of a read/write command (0-based field plus one).
	pub fn block_count(&self) -> u16 {
		((self.cdw12 & 0xFFFF) as u16).saturating_add(1)
	}
}

/// The fixed 16-byte NVMe completion queue entry.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct NvmeCompletion {
	/// Command-specific result / completion dword 0.
	pub result: u32,
	/// Submission queue head pointer.
	pub sq_head: u16,
	/// Submission queue identifier.
	pub sq_id: u16,
	/// Command identifier echoed from the submission.
	pub cid: u16,
	/// Phase tag.
	pub phase: bool,
	/// Status field: status code in bits 0..8 and type in bits 8..11.
	pub status: u16,
}

impl NvmeCompletion {
	/// A successful completion for `cid`.
	pub fn success(cid: u16) -> NvmeCompletion {
		NvmeCompletion {
			result: 0,
			sq_head: 0,
			sq_id: 0,
			cid,
			phase: true,
			status: STATUS_SUCCESS,
		}
	}

	/// Decode the 16-byte entry.
	pub fn decode(buf: &[u8; COMPLETION_ENTRY_SIZE]) -> NvmeCompletion {
		let dw3 = get_u32(buf, 12);
		NvmeCompletion {
			result: get_u32(buf, 0),
			sq_head: get_u16(buf, 8),
			sq_id: get_u16(buf, 10),
			cid: (dw3 & 0xFFFF) as u16,
			phase: (dw3 >> 16) & 1 != 0,
			status: ((dw3 >> 17) & 0xFFFF) as u16,
		}
	}

	/// Encode the 16-byte entry.
	pub fn encode(&self) -> [u8; COMPLETION_ENTRY_SIZE] {
		let mut out = [0u8; COMPLETION_ENTRY_SIZE];
		put_u32(&mut out, 0, self.result);
		put_u16(&mut out, 8, self.sq_head);
		put_u16(&mut out, 10, self.sq_id);
		let dw3 = (self.cid as u32) | ((self.phase as u32) << 16) | (((self.status as u32) & 0x7FF) << 17);
		put_u32(&mut out, 12, dw3);
		out
	}

	/// The status code (low 8 bits of the status field).
	pub fn status_code(&self) -> u8 {
		(self.status & 0xFF) as u8
	}

	/// The status code type (bits 8..11).
	pub fn status_type(&self) -> u8 {
		((self.status >> 8) & 0x7) as u8
	}

	/// Check the completion status and return the result.
	pub fn check(&self) -> Result<u32, NvmeError> {
		status_result(self.status)?;
		Ok(self.result)
	}
}

/// Build a status field from a status code type and status code.
pub fn completion_status(code_type: u8, code: u8) -> u16 {
	((code_type as u16) << 8) | code as u16
}

/// Map an NVMe status field onto the driver error.
pub fn status_result(status: u16) -> Result<(), NvmeError> {
	if status == STATUS_SUCCESS {
		return Ok(());
	}
	let code = (status & 0xFF) as u8;
	match code {
		SC_INVALID_OPCODE => Err(NvmeError::InvalidOpcode),
		SC_INVALID_FIELD => Err(NvmeError::InvalidField),
		SC_LBA_RANGE => Err(NvmeError::OutOfRange),
		SC_INTERNAL => Err(NvmeError::Io),
		_ => Err(NvmeError::BadStatus(status)),
	}
}

/// Why an NVMe driver call failed.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum NvmeError {
	/// The submission/completion ring is full.
	QueueFull,
	/// The queue depth is not a power of two in 2..=256.
	BadQueueSize,
	/// The device answered an unmapped status field.
	BadStatus(u16),
	/// The device refused the command opcode.
	InvalidOpcode,
	/// The command field or block geometry is invalid.
	InvalidField,
	/// The LBA is past the namespace's last block.
	OutOfRange,
	/// The device reported an internal/I/O failure.
	Io,
	/// The caller's buffer is too small for the transfer.
	BufferTooSmall,
	/// The command is outside the modelled set.
	Unsupported,
}

impl NvmeError {
	/// Stable short code for kernel log lines and tests.
	pub fn code(self) -> &'static str {
		match self {
			NvmeError::QueueFull => "JNVME_QUEUE_FULL",
			NvmeError::BadQueueSize => "JNVME_BAD_QUEUE_SIZE",
			NvmeError::BadStatus(_) => "JNVME_BAD_STATUS",
			NvmeError::InvalidOpcode => "JNVME_INVALID_OPCODE",
			NvmeError::InvalidField => "JNVME_INVALID_FIELD",
			NvmeError::OutOfRange => "JNVME_OUT_OF_RANGE",
			NvmeError::Io => "JNVME_IO",
			NvmeError::BufferTooSmall => "JNVME_BUFFER_TOO_SMALL",
			NvmeError::Unsupported => "JNVME_UNSUPPORTED",
		}
	}
}

/// Parsed CAP register fields.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct Capabilities {
	/// Maximum queue entries supported (MQES + 1).
	pub max_queue_entries: u32,
	/// Contiguous queues required.
	pub contiguous_queues: bool,
	/// Timeout in 500 ms units.
	pub timeout: u8,
	/// Doorbell stride as a power of two (4 << dstrd bytes).
	pub dstrd: u8,
	/// NVM command set supported.
	pub nvm_command_set: bool,
	/// Minimum memory page size as a power of two (4096 << mpsmin).
	pub mpsmin: u8,
	/// Maximum memory page size as a power of two.
	pub mpsmax: u8,
}

/// Parse the 64-bit CAP register.
pub fn parse_cap(cap: u64) -> Capabilities {
	Capabilities {
		max_queue_entries: ((cap & 0xFFFF) as u32) + 1,
		contiguous_queues: (cap >> 16) & 1 != 0,
		timeout: ((cap >> 24) & 0xFF) as u8,
		dstrd: ((cap >> 32) & 0xF) as u8,
		nvm_command_set: (cap >> 37) & 1 != 0,
		mpsmin: ((cap >> 48) & 0xF) as u8,
		mpsmax: ((cap >> 52) & 0xF) as u8,
	}
}

/// Encode the CC register: enable the controller with the fixed 64-byte SQ and
/// 16-byte CQ entries and `mps` as the page-size exponent (0 = 4 KiB).
pub fn controller_config(mps: u8, iosqes: u8, iocqes: u8) -> Result<u32, NvmeError> {
	if iosqes != 6 || iocqes != 4 || mps > 4 {
		return Err(NvmeError::InvalidField);
	}
	Ok(((iosqes as u32) << 16) | ((iocqes as u32) << 20) | (((mps & 0xF) as u32) << 7) | 0x1)
}

/// True when CSTS reports ready with no controller fatal status.
pub fn csts_ready(csts: u32) -> bool {
	csts & 1 != 0 && csts & 2 == 0
}

/// True when CSTS reports a controller fatal status.
pub fn csts_fatal(csts: u32) -> bool {
	csts & 2 != 0
}

/// Encode the AQA register for an admin queue of `depth` entries.
pub fn admin_queue_attributes(depth: u16) -> Result<u32, NvmeError> {
	if depth < 2 || depth > 4096 || !depth.is_power_of_two() {
		return Err(NvmeError::BadQueueSize);
	}
	let size = (depth - 1) as u32;
	Ok((size << 16) | size)
}

/// The doorbell offset for queue `qid`: SQ tail when `completion` is false,
/// CQ head when true (queue 0 is the admin queue).
pub fn doorbell_offset(qid: u16, completion: bool) -> u64 {
	DOORBELL_BASE + ((qid as u64) * 2 + (completion as u64)) * 4
}

/// Where the second PRP entry points.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Prp2 {
	/// No second entry (the transfer fits one page).
	None,
	/// The second page address (the transfer fits two pages).
	Page(u64),
	/// The physical address of the PRP list holding the remaining pages.
	List(u64),
}

/// A planned PRP transfer.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct PrpPlan {
	/// First PRP entry (the first page address).
	pub prp1: u64,
	/// The second PRP entry.
	pub prp2: Prp2,
	/// Pages the transfer spans.
	pub pages: usize,
	/// Entries written into the caller's PRP list (0, 0 or pages - 2).
	pub list_len: usize,
}

/// Plan the PRP entries for a page-aligned `base` transfer of `len` bytes.
/// One page needs only PRP1, two pages use PRP2 as the second page, and more
/// pages fill `list` with the remaining page addresses and point PRP2 at
/// `list_phys`.
pub fn plan_prp(
	base: u64,
	len: usize,
	page_size: usize,
	list_phys: u64,
	list: &mut [u64],
) -> Result<PrpPlan, NvmeError> {
	if len == 0 || base == 0 {
		return Err(NvmeError::InvalidField);
	}
	if page_size < 512 || !page_size.is_power_of_two() {
		return Err(NvmeError::InvalidField);
	}
	if base % page_size as u64 != 0 {
		return Err(NvmeError::InvalidField);
	}
	let pages = (len + page_size - 1) / page_size;
	if pages == 1 {
		return Ok(PrpPlan {
			prp1: base,
			prp2: Prp2::None,
			pages,
			list_len: 0,
		});
	}
	if pages == 2 {
		return Ok(PrpPlan {
			prp1: base,
			prp2: Prp2::Page(base + page_size as u64),
			pages,
			list_len: 0,
		});
	}
	let entries = pages - 2;
	if list.len() < entries {
		return Err(NvmeError::BufferTooSmall);
	}
	if list_phys == 0 {
		return Err(NvmeError::InvalidField);
	}
	for (i, slot) in list[..entries].iter_mut().enumerate() {
		*slot = base + (page_size as u64) * (2 + i) as u64;
	}
	Ok(PrpPlan {
		prp1: base,
		prp2: Prp2::List(list_phys),
		pages,
		list_len: entries,
	})
}

/// Fixed page-aligned DMA address the host transport seam hands to commands.
pub const HOST_DMA_BASE: u64 = 0x1000_0000;
/// Fixed PRP list address paired with `HOST_DMA_BASE`.
pub const HOST_PRP_LIST: u64 = 0x1000_F000;

/// A bounded submission/completion queue ring: tail pointers, head pointer
/// and the completion phase tag.
#[derive(Clone, Copy, Debug)]
pub struct QueueRing {
	depth: u16,
	sq_tail: u16,
	cq_head: u16,
	cq_tail: u16,
	phase: bool,
	in_flight: u16,
	posted: u16,
}

impl QueueRing {
	/// Build a ring of `depth` entries (a power of two in 2..=256).
	pub fn new(depth: u16) -> Result<QueueRing, NvmeError> {
		if depth < 2 || depth > QUEUE_MAX_DEPTH || !depth.is_power_of_two() {
			return Err(NvmeError::BadQueueSize);
		}
		Ok(QueueRing {
			depth,
			sq_tail: 0,
			cq_head: 0,
			cq_tail: 0,
			phase: false,
			in_flight: 0,
			posted: 0,
		})
	}

	/// Queue depth.
	pub fn depth(&self) -> u16 {
		self.depth
	}

	/// Next free submission slot (tail).
	pub fn sq_tail(&self) -> u16 {
		self.sq_tail
	}

	/// Next completion slot the device will post to.
	pub fn cq_tail(&self) -> u16 {
		self.cq_tail
	}

	/// Next completion slot the host will consume.
	pub fn cq_head(&self) -> u16 {
		self.cq_head
	}

	/// Phase tag the consumer currently expects.
	pub fn expected_phase(&self) -> bool {
		self.phase
	}

	/// Commands submitted and not yet consumed.
	pub fn in_flight(&self) -> u16 {
		self.in_flight
	}

	/// Push a submission: returns the slot index and advances the SQ tail.
	pub fn push_command(&mut self) -> Result<u16, NvmeError> {
		if self.in_flight >= self.depth - 1 {
			return Err(NvmeError::QueueFull);
		}
		let slot = self.sq_tail;
		self.sq_tail = (self.sq_tail + 1) % self.depth;
		self.in_flight += 1;
		Ok(slot)
	}

	/// The device posts a completion: returns the CQ slot index and advances
	/// the CQ tail.
	pub fn post_completion(&mut self) -> Result<u16, NvmeError> {
		if self.posted >= self.depth - 1 {
			return Err(NvmeError::QueueFull);
		}
		let slot = self.cq_tail;
		self.cq_tail = (self.cq_tail + 1) % self.depth;
		self.posted += 1;
		Ok(slot)
	}

	/// Pop a completion when its phase tag matches the expected phase and one
	/// is posted. Advances the CQ head, flips the phase on a wrap and returns
	/// the slot index.
	pub fn pop_completion(&mut self, entry_phase: bool) -> Option<u16> {
		if self.posted == 0 || entry_phase != self.phase {
			return None;
		}
		let slot = self.cq_head;
		self.cq_head = (self.cq_head + 1) % self.depth;
		if self.cq_head == 0 {
			self.phase = !self.phase;
		}
		self.posted -= 1;
		if self.in_flight > 0 {
			self.in_flight -= 1;
		}
		Some(slot)
	}
}

/// The controller/namespace identify summary.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct NamespaceInfo {
	/// Namespace size in logical blocks.
	pub nsze: u64,
	/// Namespace capacity in logical blocks.
	pub ncap: u64,
	/// Namespace utilisation in logical blocks.
	pub nuse: u64,
	/// Active LBA format index (FLBAS low nibble).
	pub flbas: u8,
	/// LBA data size in bytes (512 or 4096).
	pub block_size: u16,
}

/// Parse the 4096-byte Identify Namespace buffer (FLBAS LBA format, LBA data
/// size 512 or 4096).
pub fn parse_identify_namespace(buf: &[u8; IDENTIFY_SIZE]) -> Result<NamespaceInfo, NvmeError> {
	let nsze = get_u64(buf, 0);
	if nsze == 0 {
		return Err(NvmeError::InvalidField);
	}
	let flbas = buf[26] & 0x0F;
	if flbas >= 16 {
		return Err(NvmeError::InvalidField);
	}
	let layout = 128 + flbas as usize * 4;
	if layout + 4 > buf.len() {
		return Err(NvmeError::InvalidField);
	}
	let lbaf = get_u32(buf, layout);
	let lbads = ((lbaf >> 16) & 0xFF) as u8;
	let block_size = match lbads {
		9 => 512u16,
		12 => 4096u16,
		_ => return Err(NvmeError::InvalidField),
	};
	Ok(NamespaceInfo {
		nsze,
		ncap: get_u64(buf, 8),
		nuse: get_u64(buf, 16),
		flbas,
		block_size,
	})
}

/// Build a minimal Identify Namespace buffer for a namespace of `nsze` blocks
/// with `block_size` bytes per LBA (512 or 4096).
pub fn build_identify_namespace(nsze: u64, block_size: u16, out: &mut [u8; IDENTIFY_SIZE]) -> Result<(), NvmeError> {
	let lbads: u32 = match block_size {
		512 => 9,
		4096 => 12,
		_ => return Err(NvmeError::InvalidField),
	};
	if nsze == 0 {
		return Err(NvmeError::InvalidField);
	}
	for byte in out.iter_mut() {
		*byte = 0;
	}
	put_u64(out, 0, nsze);
	put_u64(out, 8, nsze);
	put_u64(out, 16, nsze);
	out[26] = 0;
	put_u32(out, 128, lbads << 16);
	Ok(())
}

/// The Identify Controller summary.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct ControllerInfo {
	/// PCI vendor id.
	pub vid: u16,
	/// PCI subsystem vendor id.
	pub ssvid: u16,
	/// Serial number bytes as reported.
	pub serial: [u8; 20],
	/// Serial number length after trimming padding.
	pub serial_len: u8,
	/// Model number bytes as reported.
	pub model: [u8; 40],
	/// Model number length after trimming padding.
	pub model_len: u8,
	/// Firmware revision bytes as reported.
	pub firmware: [u8; 8],
	/// Firmware revision length after trimming padding.
	pub firmware_len: u8,
	/// Maximum data transfer pages (MDTS).
	pub mdts: u8,
	/// Controller id.
	pub cntlid: u16,
	/// NVM subsystem version (NVMe Major.Minor.Tertiary packed).
	pub version: u32,
}

fn trimmed_len(bytes: &[u8]) -> u8 {
	let mut n = bytes.len();
	while n > 0 {
		let byte = bytes[n - 1];
		if byte == 0 || byte == b' ' {
			n -= 1;
		}
		else {
			break;
		}
	}
	n as u8
}

fn as_text(bytes: &[u8], len: u8) -> &str {
	let n = (len as usize).min(bytes.len());
	core::str::from_utf8(&bytes[..n]).unwrap_or("")
}

impl ControllerInfo {
	/// Serial number text.
	pub fn serial(&self) -> &str {
		as_text(&self.serial, self.serial_len)
	}

	/// Model number text.
	pub fn model(&self) -> &str {
		as_text(&self.model, self.model_len)
	}

	/// Firmware revision text.
	pub fn firmware(&self) -> &str {
		as_text(&self.firmware, self.firmware_len)
	}
}

/// Parse the 4096-byte Identify Controller buffer.
pub fn parse_identify_controller(buf: &[u8; IDENTIFY_SIZE]) -> Result<ControllerInfo, NvmeError> {
	let vid = get_u16(buf, 0);
	let ssvid = get_u16(buf, 2);
	if vid == 0 || vid == 0xFFFF {
		return Err(NvmeError::InvalidField);
	}
	let mut serial = [0u8; 20];
	let mut model = [0u8; 40];
	let mut firmware = [0u8; 8];
	serial.copy_from_slice(&buf[4..24]);
	model.copy_from_slice(&buf[24..64]);
	firmware.copy_from_slice(&buf[64..72]);
	let serial_len = trimmed_len(&serial);
	let model_len = trimmed_len(&model);
	let firmware_len = trimmed_len(&firmware);
	Ok(ControllerInfo {
		vid,
		ssvid,
		serial,
		serial_len,
		model,
		model_len,
		firmware,
		firmware_len,
		mdts: buf[77],
		cntlid: get_u16(buf, 78),
		version: get_u32(buf, 80),
	})
}

/// Build an Identify Controller buffer for the mock device.
pub fn build_identify_controller(out: &mut [u8; IDENTIFY_SIZE]) {
	for byte in out.iter_mut() {
		*byte = 0;
	}
	put_u16(out, 0, 0x144D);
	put_u16(out, 2, 0x144D);
	let serial = b"J-NVME-0001";
	out[4..4 + serial.len()].copy_from_slice(serial);
	let model = b"JawnOS NVMe 512G";
	out[24..24 + model.len()].copy_from_slice(model);
	let firmware = b"1.0     ";
	out[64..64 + firmware.len()].copy_from_slice(firmware);
	out[77] = 5;
	put_u16(out, 78, 1);
	put_u32(out, 80, 0x0001_0400);
}

/// Which queue a command is submitted on (admin and I/O opcodes share
/// numbers, e.g. 0x01 is Create I/O SQ on the admin queue and Write on an I/O
/// queue).
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum NvmeQueue {
	/// The admin queue (Identify, Create/Delete I/O queues).
	Admin,
	/// An I/O queue (Read/Write).
	Io,
}

/// The transport an NVMe driver plugs in behind: a real MMIO/doorbell
/// transport in the kernel, [`MockNvme`] in host tests. `submit` carries the
/// queue, one command and its data buffer (`data` is empty for admin commands
/// without a transfer) and returns the completion.
pub trait NvmeTransport {
	/// Submit one command with its data buffer on `queue`.
	fn submit(
		&mut self,
		queue: NvmeQueue,
		command: &NvmeCommand,
		data: &mut [u8],
	) -> Result<NvmeCompletion, NvmeError>;
}

/// A RAM-backed mock NVMe controller for host tests: one namespace (`nsid` 1)
/// over a caller buffer, with controller/namespace Identify and admin queue
/// creation recorded.
pub struct MockNvme<'a> {
	data: &'a mut [u8],
	block_size: u16,
	capacity_lbas: u64,
	commands: u32,
	reads: u32,
	writes: u32,
	cq_ids: [u16; 4],
	cq_count: u8,
	sq_ids: [u16; 4],
	sq_depth: [u16; 4],
	sq_count: u8,
}

impl<'a> MockNvme<'a> {
	/// Wrap a namespace buffer of `block_size`-byte LBAs.
	pub fn new(data: &'a mut [u8], block_size: u16) -> Result<MockNvme<'a>, NvmeError> {
		if block_size != 512 && block_size != 4096 {
			return Err(NvmeError::InvalidField);
		}
		if data.is_empty() || data.len() % block_size as usize != 0 {
			return Err(NvmeError::InvalidField);
		}
		let capacity_lbas = (data.len() / block_size as usize) as u64;
		Ok(MockNvme {
			data,
			block_size,
			capacity_lbas,
			commands: 0,
			reads: 0,
			writes: 0,
			cq_ids: [0u16; 4],
			cq_count: 0,
			sq_ids: [0u16; 4],
			sq_depth: [0u16; 4],
			sq_count: 0,
		})
	}

	/// Commands received.
	pub fn commands(&self) -> u32 {
		self.commands
	}

	/// Read commands served.
	pub fn reads(&self) -> u32 {
		self.reads
	}

	/// Write commands served.
	pub fn writes(&self) -> u32 {
		self.writes
	}

	/// I/O submission queues created.
	pub fn sq_count(&self) -> u8 {
		self.sq_count
	}

	/// I/O completion queues created.
	pub fn cq_count(&self) -> u8 {
		self.cq_count
	}

	/// The depth of created queue `index`.
	pub fn sq_depth(&self, index: usize) -> Option<u16> {
		if index < self.sq_count as usize {
			Some(self.sq_depth[index])
		}
		else {
			None
		}
	}

	/// Namespace capacity in logical blocks.
	pub fn capacity_lbas(&self) -> u64 {
		self.capacity_lbas
	}

	/// The mock namespace's block size.
	pub fn block_size(&self) -> u16 {
		self.block_size
	}

	/// Direct read of the mock backing store (for test assertions).
	pub fn raw(&self) -> &[u8] {
		self.data
	}

	fn reply(cid: u16, status_code: u8) -> NvmeCompletion {
		let mut completion = NvmeCompletion::success(cid);
		if status_code != 0 {
			completion.status = completion_status(0, status_code);
		}
		completion
	}
}

impl<'a> NvmeTransport for MockNvme<'a> {
	fn submit(
		&mut self,
		queue: NvmeQueue,
		command: &NvmeCommand,
		data: &mut [u8],
	) -> Result<NvmeCompletion, NvmeError> {
		self.commands = self.commands.saturating_add(1);
		let cid = command.cid;
		match (queue, command.opcode) {
			(NvmeQueue::Admin, OP_ADMIN_IDENTIFY) => {
				if data.len() < IDENTIFY_SIZE {
					return Err(NvmeError::BufferTooSmall);
				}
				let cns = (command.cdw10 & 0xFF) as u8;
				match cns {
					CNS_CONTROLLER => {
						let mut buf = [0u8; IDENTIFY_SIZE];
						build_identify_controller(&mut buf);
						data[..IDENTIFY_SIZE].copy_from_slice(&buf);
						Ok(Self::reply(cid, 0))
					}
					CNS_NAMESPACE => {
						if command.nsid != 1 {
							return Ok(Self::reply(cid, SC_INVALID_FIELD));
						}
						let mut buf = [0u8; IDENTIFY_SIZE];
						build_identify_namespace(self.capacity_lbas, self.block_size, &mut buf)?;
						data[..IDENTIFY_SIZE].copy_from_slice(&buf);
						Ok(Self::reply(cid, 0))
					}
					_ => Ok(Self::reply(cid, SC_INVALID_FIELD)),
				}
			}
			(NvmeQueue::Admin, OP_ADMIN_CREATE_IO_CQ) => {
				let qid = (command.cdw10 & 0xFFFF) as u16;
				let depth = ((command.cdw10 >> 16) & 0xFFFF) as u16 + 1;
				if qid == 0 || depth < 2 || depth > QUEUE_MAX_DEPTH || !depth.is_power_of_two() {
					return Ok(Self::reply(cid, SC_INVALID_FIELD));
				}
				if self.cq_count as usize >= self.cq_ids.len() {
					return Ok(Self::reply(cid, SC_INVALID_FIELD));
				}
				self.cq_ids[self.cq_count as usize] = qid;
				self.cq_count += 1;
				Ok(Self::reply(cid, 0))
			}
			(NvmeQueue::Admin, OP_ADMIN_CREATE_IO_SQ) => {
				let qid = (command.cdw10 & 0xFFFF) as u16;
				let depth = ((command.cdw10 >> 16) & 0xFFFF) as u16 + 1;
				let cqid = ((command.cdw11 >> 16) & 0xFFFF) as u16;
				if qid == 0 || depth < 2 || depth > QUEUE_MAX_DEPTH || !depth.is_power_of_two() {
					return Ok(Self::reply(cid, SC_INVALID_FIELD));
				}
				if cqid != 0 && !self.cq_ids[..self.cq_count as usize].contains(&cqid) {
					return Ok(Self::reply(cid, SC_INVALID_FIELD));
				}
				if self.sq_count as usize >= self.sq_ids.len() {
					return Ok(Self::reply(cid, SC_INVALID_FIELD));
				}
				self.sq_ids[self.sq_count as usize] = qid;
				self.sq_depth[self.sq_count as usize] = depth;
				self.sq_count += 1;
				Ok(Self::reply(cid, 0))
			}
			(NvmeQueue::Io, OP_IO_READ) | (NvmeQueue::Io, OP_IO_WRITE) => {
				if command.nsid != 1 {
					return Ok(Self::reply(cid, SC_INVALID_FIELD));
				}
				let slba = command.slba();
				let blocks = command.block_count() as u64;
				let end = match slba.checked_add(blocks) {
					Some(end) => end,
					None => return Ok(Self::reply(cid, SC_LBA_RANGE)),
				};
				if end > self.capacity_lbas {
					return Ok(Self::reply(cid, SC_LBA_RANGE));
				}
				let bytes = (blocks as usize).saturating_mul(self.block_size as usize);
				if data.len() < bytes {
					return Err(NvmeError::BufferTooSmall);
				}
				let start = (slba as usize).saturating_mul(self.block_size as usize);
				let stop = start + bytes;
				if command.opcode == OP_IO_READ {
					data[..bytes].copy_from_slice(&self.data[start..stop]);
					self.reads = self.reads.saturating_add(1);
				}
				else {
					self.data[start..stop].copy_from_slice(&data[..bytes]);
					self.writes = self.writes.saturating_add(1);
				}
				Ok(Self::reply(cid, 0))
			}
			_ => Ok(Self::reply(cid, SC_INVALID_OPCODE)),
		}
	}
}

/// An NVMe namespace as a [`BlockDevice`] over a transport.
pub struct NvmeDisk<T: NvmeTransport> {
	transport: T,
	nsid: u32,
	block_size: u16,
	namespace_blocks: u64,
	next_cid: u16,
}

impl<T: NvmeTransport> NvmeDisk<T> {
	/// Identify `nsid` on the transport and build the disk.
	pub fn identify(mut transport: T, nsid: u32) -> Result<NvmeDisk<T>, NvmeError> {
		if nsid == 0 {
			return Err(NvmeError::InvalidField);
		}
		let mut nsbuf = [0u8; IDENTIFY_SIZE];
		let command = NvmeCommand::admin_identify(1, CNS_NAMESPACE, 0).with_nsid(nsid);
		let completion = transport.submit(NvmeQueue::Admin, &command, &mut nsbuf)?;
		completion.check()?;
		let info = parse_identify_namespace(&nsbuf)?;
		Ok(NvmeDisk {
			transport,
			nsid,
			block_size: info.block_size,
			namespace_blocks: info.nsze,
			next_cid: 2,
		})
	}

	/// Controller facts from Identify Controller.
	pub fn controller(&mut self) -> Result<ControllerInfo, NvmeError> {
		let mut buf = [0u8; IDENTIFY_SIZE];
		let cid = self.alloc_cid();
		let command = NvmeCommand::admin_identify(cid, CNS_CONTROLLER, HOST_DMA_BASE);
		let completion = self.transport.submit(NvmeQueue::Admin, &command, &mut buf)?;
		completion.check()?;
		parse_identify_controller(&buf)
	}

	/// Create I/O completion and submission queues `qid` of `depth` entries.
	pub fn create_io_queues(&mut self, qid: u16, depth: u16) -> Result<(), NvmeError> {
		if qid == 0 || depth < 2 || depth > QUEUE_MAX_DEPTH || !depth.is_power_of_two() {
			return Err(NvmeError::BadQueueSize);
		}
		let cq_cid = self.alloc_cid();
		let cq = NvmeCommand::admin_create_io_cq(cq_cid, qid, depth, HOST_DMA_BASE, 0);
		let completion = self.transport.submit(NvmeQueue::Admin, &cq, &mut [])?;
		completion.check()?;
		let sq_cid = self.alloc_cid();
		let sq = NvmeCommand::admin_create_io_sq(sq_cid, qid, depth, HOST_DMA_BASE + 0x4000, qid, 0);
		let completion = self.transport.submit(NvmeQueue::Admin, &sq, &mut [])?;
		completion.check()?;
		Ok(())
	}

	/// LBA data size in bytes.
	pub fn block_size(&self) -> u16 {
		self.block_size
	}

	/// Namespace size in logical blocks.
	pub fn namespace_blocks(&self) -> u64 {
		self.namespace_blocks
	}

	/// The underlying transport.
	pub fn into_transport(self) -> T {
		self.transport
	}

	fn alloc_cid(&mut self) -> u16 {
		let cid = self.next_cid;
		self.next_cid = self.next_cid.wrapping_add(1);
		if self.next_cid == 0 {
			self.next_cid = 1;
		}
		cid
	}

	/// Read `out.len() / block_size` logical blocks starting at `slba`.
	pub fn read_lba(&mut self, slba: u64, out: &mut [u8]) -> Result<(), NvmeError> {
		if out.is_empty() || out.len() % self.block_size as usize != 0 {
			return Err(NvmeError::InvalidField);
		}
		let blocks = (out.len() / self.block_size as usize) as u16;
		let (prp1, prp2) = transfer_prp(out.len())?;
		let cid = self.alloc_cid();
		let command = NvmeCommand::io_read(self.nsid, cid, slba, blocks, prp1, prp2);
		let completion = self.transport.submit(NvmeQueue::Io, &command, out)?;
		completion.check()?;
		Ok(())
	}

	/// Write `input.len() / block_size` logical blocks starting at `slba`.
	pub fn write_lba(&mut self, slba: u64, input: &[u8]) -> Result<(), NvmeError> {
		if input.is_empty() || input.len() % self.block_size as usize != 0 {
			return Err(NvmeError::InvalidField);
		}
		let blocks = (input.len() / self.block_size as usize) as u16;
		let (prp1, prp2) = transfer_prp(input.len())?;
		let cid = self.alloc_cid();
		let command = NvmeCommand::io_write(self.nsid, cid, slba, blocks, prp1, prp2);
		let completion = self.submit_readonly(&command, input)?;
		completion.check()?;
		Ok(())
	}

	fn submit_readonly(&mut self, command: &NvmeCommand, input: &[u8]) -> Result<NvmeCompletion, NvmeError> {
		// The transport seam takes a mutable data buffer; the write path hands
		// the bytes through a bounded stack copy up to one LBA.
		if input.len() > 4096 {
			return Err(NvmeError::BufferTooSmall);
		}
		let mut buffer = [0u8; 4096];
		buffer[..input.len()].copy_from_slice(input);
		self.transport.submit(NvmeQueue::Io, command, &mut buffer[..input.len()])
	}
}

fn transfer_prp(len: usize) -> Result<(u64, u64), NvmeError> {
	let mut list = [0u64; 512];
	let plan = plan_prp(HOST_DMA_BASE, len, 4096, HOST_PRP_LIST, &mut list)?;
	let prp2 = match plan.prp2 {
		Prp2::None => 0,
		Prp2::Page(addr) => addr,
		Prp2::List(addr) => addr,
	};
	Ok((plan.prp1, prp2))
}

fn block_error(error: NvmeError) -> BlockError {
	match error {
		NvmeError::OutOfRange => BlockError::OutOfRange,
		NvmeError::BufferTooSmall => BlockError::Device,
		_ => BlockError::Io,
	}
}

impl<T: NvmeTransport> BlockDevice for NvmeDisk<T> {
	fn block_count(&self) -> usize {
		let per_lba = (self.block_size as u64) / BLOCK_SIZE as u64;
		let blocks = self.namespace_blocks.saturating_mul(per_lba);
		if blocks > usize::MAX as u64 {
			usize::MAX
		}
		else {
			blocks as usize
		}
	}

	fn read_block(&mut self, index: usize, output: &mut [u8; BLOCK_SIZE]) -> Result<(), BlockError> {
		if index >= self.block_count() {
			return Err(BlockError::OutOfRange);
		}
		let per_lba = (self.block_size as usize) / BLOCK_SIZE;
		let lba = (index / per_lba) as u64;
		let offset = (index % per_lba) * BLOCK_SIZE;
		if per_lba == 1 {
			return self.read_lba(lba, output).map_err(block_error);
		}
		let mut buffer = [0u8; 4096];
		let slice = &mut buffer[..self.block_size as usize];
		self.read_lba(lba, slice).map_err(block_error)?;
		output.copy_from_slice(&slice[offset..offset + BLOCK_SIZE]);
		Ok(())
	}

	fn write_block(&mut self, index: usize, input: &[u8; BLOCK_SIZE]) -> Result<(), BlockError> {
		if index >= self.block_count() {
			return Err(BlockError::OutOfRange);
		}
		let per_lba = (self.block_size as usize) / BLOCK_SIZE;
		let lba = (index / per_lba) as u64;
		let offset = (index % per_lba) * BLOCK_SIZE;
		if per_lba == 1 {
			return self.write_lba(lba, input).map_err(block_error);
		}
		let mut buffer = [0u8; 4096];
		let slice = &mut buffer[..self.block_size as usize];
		self.read_lba(lba, slice).map_err(block_error)?;
		slice[offset..offset + BLOCK_SIZE].copy_from_slice(input);
		self.write_lba(lba, &buffer[..self.block_size as usize]).map_err(block_error)
	}
}

#[cfg(test)]
mod tests {
	use super::*;

	fn identify_buf() -> [u8; IDENTIFY_SIZE] {
		let mut buf = [0u8; IDENTIFY_SIZE];
		build_identify_namespace(2048, 512, &mut buf).expect("identify");
		buf
	}

	#[test]
	fn command_encodes_and_decodes_all_fields() {
		let mut raw = [0u8; SUBMISSION_ENTRY_SIZE];
		let read = NvmeCommand::io_read(1, 0x1234, 0x0000_0001_0000_0002, 8, 0x1000_0000, 0x1000_1000);
		read.encode(&mut raw);
		assert_eq!(raw[0], OP_IO_READ);
		assert_eq!(u16::from_le_bytes([raw[2], raw[3]]), 0x1234);
		assert_eq!(u32::from_le_bytes([raw[4], raw[5], raw[6], raw[7]]), 1);
		assert_eq!(u64::from_le_bytes(raw[24..32].try_into().unwrap()), 0x1000_0000);
		assert_eq!(u64::from_le_bytes(raw[32..40].try_into().unwrap()), 0x1000_1000);
		let decoded = NvmeCommand::decode(&raw);
		assert_eq!(decoded.opcode, OP_IO_READ);
		assert_eq!(decoded.cid, 0x1234);
		assert_eq!(decoded.nsid, 1);
		assert_eq!(decoded.slba(), 0x0000_0001_0000_0002);
		assert_eq!(decoded.block_count(), 8);
		assert_eq!(decoded.prp1, 0x1000_0000);
		assert_eq!(decoded.prp2, 0x1000_1000);
		let identify = NvmeCommand::admin_identify(7, CNS_NAMESPACE, 0x2000_0000);
		identify.encode(&mut raw);
		assert_eq!(raw[0], OP_ADMIN_IDENTIFY);
		assert_eq!(NvmeCommand::decode(&raw).cdw10, 0);
		let cq = NvmeCommand::admin_create_io_cq(8, 1, 16, 0x3000_0000, 2);
		assert_eq!(cq.cdw10 & 0xFFFF, 1);
		assert_eq!(cq.cdw10 >> 16, 15);
		assert_eq!(cq.cdw11, (2 << 16) | 0x3);
		let sq = NvmeCommand::admin_create_io_sq(9, 1, 8, 0x3000_4000, 1, 2);
		assert_eq!(sq.cdw10, (7 << 16) | 1);
		assert_eq!(sq.cdw11, (1 << 16) | (2 << 1) | 0x1);
		let write = NvmeCommand::io_write(1, 10, 4, 1, 0x1000_0000, 0);
		assert_eq!(write.opcode, OP_IO_WRITE);
		assert_eq!(write.cdw12, 0);
		assert_eq!(write.block_count(), 1);
	}

	#[test]
	fn completion_decodes_status_phase_and_sq_head() {
		let completion = NvmeCompletion {
			result: 0xDEAD_BEEF,
			sq_head: 7,
			sq_id: 1,
			cid: 0x0042,
			phase: false,
			status: completion_status(1, SC_INVALID_OPCODE),
		};
		let raw = completion.encode();
		let decoded = NvmeCompletion::decode(&raw);
		assert_eq!(decoded, completion);
		assert_eq!(decoded.status_code(), SC_INVALID_OPCODE);
		assert_eq!(decoded.status_type(), 1);
		assert_eq!(decoded.check(), Err(NvmeError::InvalidOpcode));
		let good = NvmeCompletion::success(9);
		assert_eq!(good.check(), Ok(0));
		assert_eq!(status_result(completion_status(0, SC_INVALID_FIELD)), Err(NvmeError::InvalidField));
		assert_eq!(status_result(completion_status(0, SC_LBA_RANGE)), Err(NvmeError::OutOfRange));
		assert_eq!(status_result(completion_status(0, SC_INTERNAL)), Err(NvmeError::Io));
		let other = completion_status(0, 0x25);
		assert_eq!(status_result(other), Err(NvmeError::BadStatus(other)));
	}

	#[test]
	fn controller_registers_and_config() {
		// MQES 0x7FF (2048 entries), CQR 0, TO 10, DSTRD 0, NVM command set,
		// MPSMIN 0, MPSMAX 4.
		let cap: u64 = 0x7FF | (10 << 24) | (1 << 37) | (4 << 52);
		let fields = parse_cap(cap);
		assert_eq!(fields.max_queue_entries, 2048);
		assert!(!fields.contiguous_queues);
		assert_eq!(fields.timeout, 10);
		assert_eq!(fields.dstrd, 0);
		assert!(fields.nvm_command_set);
		assert_eq!(fields.mpsmin, 0);
		assert_eq!(fields.mpsmax, 4);
		let cc = controller_config(0, 6, 4).expect("cc");
		assert_eq!(cc & 1, 1);
		assert_eq!(cc >> 16 & 0xF, 6);
		assert_eq!(cc >> 20 & 0xF, 4);
		assert_eq!(controller_config(0, 5, 4), Err(NvmeError::InvalidField));
		assert_eq!(controller_config(0, 6, 3), Err(NvmeError::InvalidField));
		assert_eq!(controller_config(5, 6, 4), Err(NvmeError::InvalidField));
		assert!(csts_ready(1));
		assert!(!csts_ready(3));
		assert!(csts_fatal(2));
		assert!(!csts_ready(0));
		let aqa = admin_queue_attributes(32).expect("aqa");
		assert_eq!(aqa, (31 << 16) | 31);
		assert_eq!(admin_queue_attributes(1), Err(NvmeError::BadQueueSize));
		assert_eq!(admin_queue_attributes(48), Err(NvmeError::BadQueueSize));
		assert_eq!(doorbell_offset(0, false), 0x1000);
		assert_eq!(doorbell_offset(0, true), 0x1004);
		assert_eq!(doorbell_offset(2, false), 0x1010);
		assert_eq!(REG_CC, 0x14);
		assert_eq!(REG_CSTS, 0x1C);
		assert_eq!(REG_AQA, 0x24);
	}

	#[test]
	fn prp_plan_covers_one_two_and_many_pages() {
		let base = 0x1000_0000u64;
		let mut list = [0u64; 8];
		let one = plan_prp(base, 4096, 4096, 0x1000_9000, &mut list).expect("one page");
		assert_eq!(one.prp1, base);
		assert_eq!(one.prp2, Prp2::None);
		assert_eq!(one.pages, 1);
		assert_eq!(one.list_len, 0);
		let two = plan_prp(base, 8192, 4096, 0x1000_9000, &mut list).expect("two pages");
		assert_eq!(two.prp2, Prp2::Page(base + 4096));
		assert_eq!(two.pages, 2);
		let five = plan_prp(base, 5 * 4096, 4096, 0x1000_9000, &mut list).expect("five pages");
		assert_eq!(five.prp2, Prp2::List(0x1000_9000));
		assert_eq!(five.pages, 5);
		assert_eq!(five.list_len, 3);
		assert_eq!(&list[..3], &[base + 2 * 4096, base + 3 * 4096, base + 4 * 4096]);
		let mut tiny = [0u64; 1];
		assert_eq!(plan_prp(base, 4 * 4096, 4096, 0x1000_9000, &mut tiny), Err(NvmeError::BufferTooSmall));
		assert_eq!(plan_prp(base + 1, 4096, 4096, 0x1000_9000, &mut list), Err(NvmeError::InvalidField));
		assert_eq!(plan_prp(base, 0, 4096, 0x1000_9000, &mut list), Err(NvmeError::InvalidField));
		assert_eq!(plan_prp(0, 4096, 4096, 0x1000_9000, &mut list), Err(NvmeError::InvalidField));
		assert_eq!(plan_prp(base, 5 * 4096, 4096, 0, &mut list), Err(NvmeError::InvalidField));
		assert_eq!(plan_prp(base, 4096, 3000, 0x1000_9000, &mut list), Err(NvmeError::InvalidField));
		// A transfer with an unaligned last byte still spans the extra page.
		let five_and_a_bit = plan_prp(base, 4 * 4096 + 1, 4096, 0x1000_9000, &mut list).expect("five pages");
		assert_eq!(five_and_a_bit.pages, 5);
	}

	#[test]
	fn queue_ring_wraps_refuses_full_and_flips_phase() {
		assert_eq!(QueueRing::new(1).err(), Some(NvmeError::BadQueueSize));
		assert_eq!(QueueRing::new(6).err(), Some(NvmeError::BadQueueSize));
		assert!(QueueRing::new(512).is_err());
		let mut ring = QueueRing::new(4).expect("ring");
		assert_eq!(ring.expected_phase(), false);
		// Three commands fit (depth - 1); the fourth is refused.
		assert_eq!(ring.push_command(), Ok(0));
		assert_eq!(ring.push_command(), Ok(1));
		assert_eq!(ring.push_command(), Ok(2));
		assert_eq!(ring.push_command(), Err(NvmeError::QueueFull));
		assert_eq!(ring.in_flight(), 3);
		// The device posts completions; the consumer pops only matching phases.
		assert_eq!(ring.post_completion(), Ok(0));
		assert_eq!(ring.pop_completion(true), None);
		assert_eq!(ring.pop_completion(false), Some(0));
		assert_eq!(ring.post_completion(), Ok(1));
		assert_eq!(ring.pop_completion(false), Some(1));
		assert_eq!(ring.post_completion(), Ok(2));
		assert_eq!(ring.pop_completion(false), Some(2));
		assert_eq!(ring.in_flight(), 0);
		assert_eq!(ring.cq_head(), 3);
		assert_eq!(ring.expected_phase(), false);
		assert_eq!(ring.pop_completion(false), None);
		// Three more posts fill slots 3, 0 and 1; consuming slot 3 wraps the
		// CQ head to 0 and flips the expected phase.
		assert_eq!(ring.push_command(), Ok(3));
		assert_eq!(ring.push_command(), Ok(0));
		assert_eq!(ring.push_command(), Ok(1));
		assert_eq!(ring.post_completion(), Ok(3));
		assert_eq!(ring.post_completion(), Ok(0));
		assert_eq!(ring.post_completion(), Ok(1));
		assert_eq!(ring.pop_completion(true), None);
		assert_eq!(ring.pop_completion(false), Some(3));
		assert_eq!(ring.expected_phase(), true);
		assert_eq!(ring.pop_completion(false), None);
		assert_eq!(ring.pop_completion(true), Some(0));
		assert_eq!(ring.pop_completion(true), Some(1));
		assert_eq!(ring.pop_completion(true), None);
		assert_eq!(ring.cq_head(), 2);
		// The next round posts to slots 2, 3 and 0 and flips the phase back on
		// consuming slot 0.
		for _ in 0..3 {
			ring.push_command().expect("push");
			ring.post_completion().expect("complete");
		}
		assert_eq!(ring.pop_completion(true), Some(2));
		assert_eq!(ring.pop_completion(true), Some(3));
		assert_eq!(ring.expected_phase(), false);
		assert_eq!(ring.pop_completion(true), None);
		assert_eq!(ring.pop_completion(false), Some(0));
		assert_eq!(ring.expected_phase(), false);
	}

	#[test]
	fn identify_parses_controller_and_namespace() {
		let mut ns = [0u8; IDENTIFY_SIZE];
		build_identify_namespace(4096, 4096, &mut ns).expect("build");
		let info = parse_identify_namespace(&ns).expect("parse");
		assert_eq!(info.nsze, 4096);
		assert_eq!(info.ncap, 4096);
		assert_eq!(info.nuse, 4096);
		assert_eq!(info.flbas, 0);
		assert_eq!(info.block_size, 4096);
		let mut bad = ns;
		bad[128..132].copy_from_slice(&(11u32 << 16).to_le_bytes());
		assert_eq!(parse_identify_namespace(&bad), Err(NvmeError::InvalidField));
		let mut empty = [0u8; IDENTIFY_SIZE];
		build_identify_namespace(0, 512, &mut empty).expect_err("zero nsze");
		assert_eq!(build_identify_namespace(1, 1024, &mut empty), Err(NvmeError::InvalidField));
		let mut ctrl = [0u8; IDENTIFY_SIZE];
		build_identify_controller(&mut ctrl);
		let controller = parse_identify_controller(&ctrl).expect("controller");
		assert_eq!(controller.vid, 0x144D);
		assert_eq!(controller.ssvid, 0x144D);
		assert_eq!(controller.serial(), "J-NVME-0001");
		assert_eq!(controller.model(), "JawnOS NVMe 512G");
		assert_eq!(controller.firmware(), "1.0");
		assert_eq!(controller.mdts, 5);
		assert_eq!(controller.cntlid, 1);
		assert_eq!(controller.version, 0x0001_0400);
		ctrl[0] = 0xFF;
		ctrl[1] = 0xFF;
		assert_eq!(parse_identify_controller(&ctrl), Err(NvmeError::InvalidField));
	}

	#[test]
	fn mock_disk_reads_and_writes_through_identify_and_block_device() {
		let mut backing = vec![0u8; BLOCK_SIZE * 8];
		let mut disk = NvmeDisk::identify(MockNvme::new(&mut backing, 512).expect("mock"), 1).expect("identify");
		assert_eq!(disk.block_size(), 512);
		assert_eq!(disk.namespace_blocks(), 8);
		assert_eq!(disk.block_count(), 8);
		let controller = disk.controller().expect("controller");
		assert_eq!(controller.serial(), "J-NVME-0001");
		let mut block = [0u8; BLOCK_SIZE];
		for (i, byte) in block.iter_mut().enumerate() {
			*byte = (i % 251) as u8;
		}
		disk.write_block(3, &block).expect("write");
		let mut read = [0u8; BLOCK_SIZE];
		disk.read_block(3, &mut read).expect("read");
		assert_eq!(read, block);
		assert_eq!(disk.read_block(8, &mut read), Err(BlockError::OutOfRange));
		assert_eq!(disk.write_block(8, &block), Err(BlockError::OutOfRange));
		let transport = disk.into_transport();
		assert_eq!(transport.writes(), 1);
		assert_eq!(transport.reads(), 1);
		assert_eq!(&transport.raw()[3 * BLOCK_SIZE..4 * BLOCK_SIZE], &block);
	}

	#[test]
	fn disk_reads_and_writes_4096_byte_lbas_with_read_modify_write() {
		let mut backing = vec![0u8; 4096 * 4];
		let mut disk = NvmeDisk::identify(MockNvme::new(&mut backing, 4096).expect("mock"), 1).expect("identify");
		assert_eq!(disk.block_size(), 4096);
		assert_eq!(disk.block_count(), 32);
		let first = [0x11u8; BLOCK_SIZE];
		let middle = [0x22u8; BLOCK_SIZE];
		let last = [0x33u8; BLOCK_SIZE];
		// Three 512-byte blocks inside LBA 1: one read-modify-write each.
		disk.write_block(8, &first).expect("first");
		disk.write_block(9, &middle).expect("middle");
		disk.write_block(15, &last).expect("last");
		let mut read = [0u8; BLOCK_SIZE];
		disk.read_block(8, &mut read).expect("read first");
		assert_eq!(read, first);
		disk.read_block(9, &mut read).expect("read middle");
		assert_eq!(read, middle);
		disk.read_block(15, &mut read).expect("read last");
		assert_eq!(read, last);
		// LBA 0 and LBA 2 are untouched.
		disk.read_block(0, &mut read).expect("zero");
		assert_eq!(read, [0u8; BLOCK_SIZE]);
		disk.read_block(16, &mut read).expect("zero");
		assert_eq!(read, [0u8; BLOCK_SIZE]);
		let mut direct = [0u8; 4096];
		disk.read_lba(1, &mut direct).expect("read lba");
		assert_eq!(&direct[..BLOCK_SIZE], &first);
		assert_eq!(&direct[BLOCK_SIZE..2 * BLOCK_SIZE], &middle);
		assert_eq!(disk.read_lba(1, &mut direct[..100]), Err(NvmeError::InvalidField));
		assert_eq!(disk.read_block(32, &mut read), Err(BlockError::OutOfRange));
		let transport = disk.into_transport();
		assert_eq!(transport.writes(), 3);
	}

	#[test]
	fn create_io_queues_bad_commands_and_range_refusals() {
		let mut backing = vec![0u8; 512 * 4];
		let mut disk = NvmeDisk::identify(MockNvme::new(&mut backing, 512).expect("mock"), 1).expect("identify");
		assert_eq!(disk.create_io_queues(1, 16), Ok(()));
		assert_eq!(disk.create_io_queues(0, 16), Err(NvmeError::BadQueueSize));
		assert_eq!(disk.create_io_queues(1, 3), Err(NvmeError::BadQueueSize));
		let mut block = [0u8; BLOCK_SIZE];
		assert_eq!(disk.read_block(4, &mut block), Err(BlockError::OutOfRange));
		let mut direct = [0u8; 512];
		assert_eq!(disk.read_lba(4, &mut direct), Err(NvmeError::OutOfRange));
		// Direct transport probing: unknown opcode, wrong namespace and queue
		// creation naming an unknown CQ.
		let mut data = [0u8; 512];
		let unknown = NvmeCommand::new(0x7F, 1);
		let completion = disk.transport.submit(NvmeQueue::Admin, &unknown, &mut data).expect("submit");
		assert_eq!(completion.check(), Err(NvmeError::InvalidOpcode));
		let wrong_ns = NvmeCommand::io_read(9, 2, 0, 1, 0x1000_0000, 0).with_nsid(9);
		let completion = disk.transport.submit(NvmeQueue::Io, &wrong_ns, &mut data).expect("submit");
		assert_eq!(completion.check(), Err(NvmeError::InvalidField));
		let orphan_sq = NvmeCommand::admin_create_io_sq(3, 2, 8, 0x1000_0000, 7, 0);
		let completion = disk.transport.submit(NvmeQueue::Admin, &orphan_sq, &mut []).expect("submit");
		assert_eq!(completion.check(), Err(NvmeError::InvalidField));
		let transport = disk.into_transport();
		assert_eq!(transport.sq_count(), 1);
		assert_eq!(transport.cq_count(), 1);
		assert_eq!(transport.sq_depth(0), Some(16));
		assert_eq!(transport.capacity_lbas(), 4);
		assert_eq!(transport.block_size(), 512);
	}
}

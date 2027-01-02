//! J SATA/AHCI driver model (`docs/j-kernel.md` Slice 8, job 00001447).
//!
//! The host-testable AHCI/SATA protocol driver over an [`AhciTransport`]
//! seam: the generic host control and per-port register model (CAP/GHC/PI and
//! the port CLB/FB/IS/IE/CMD/TFD/SIG/SSTS/SCTL/SERR/SACT/CI registers), the
//! 20-byte Register H2D and D2H FIS with READ DMA EXT / WRITE DMA EXT /
//! IDENTIFY DEVICE / FLUSH CACHE EXT helpers, the 32-byte command header and
//! the command table/PRDT layout (with 4 MiB boundary splitting and the I flag
//! on the last entry), Identify Device parsing and an [`AhciDisk`] that
//! implements [`j_block::BlockDevice`] over DMA reads, writes and a flush.
//! No_std, allocation-free and no MMIO: the kernel's HAL supplies the real
//! transport and host tests use [`MockAhci`].
#![cfg_attr(not(test), no_std)]

use j_block::{BlockDevice, BlockError, BLOCK_SIZE};

/// Size of one ATA sector (one J block).
pub const SECTOR_SIZE: usize = 512;
/// Size of a Register H2D/D2H FIS in bytes.
pub const FIS_SIZE: usize = 20;
/// Size of one AHCI command header in bytes.
pub const COMMAND_HEADER_SIZE: usize = 32;
/// Command header stride per slot.
pub const COMMAND_SLOT_STRIDE: usize = 32;
/// Offset of the PRDT inside a command table.
pub const COMMAND_TABLE_PRDT_OFFSET: usize = 0x80;
/// Size of one PRD entry in bytes.
pub const PRD_SIZE: usize = 16;
/// A PRD must not cross a 4 MiB boundary.
pub const PRD_4MIB_BOUNDARY: u64 = 0x40_0000;
/// Bounded PRDT entries the model builds.
pub const MAX_PRDT_ENTRIES: usize = 16;
/// Size of the Identify Device buffer.
pub const IDENTIFY_SIZE: usize = 512;

/// Generic host control register offsets (ABAR).
pub const HOST_CAP: u64 = 0x00;
/// Global host control register.
pub const HOST_GHC: u64 = 0x04;
/// Interrupt status register.
pub const HOST_IS: u64 = 0x08;
/// Ports implemented register.
pub const HOST_PI: u64 = 0x0C;
/// AHCI version register.
pub const HOST_VS: u64 = 0x10;
/// Host capabilities extended.
pub const HOST_CAP2: u64 = 0x24;

/// First port register block (port 0).
pub const PORT_BASE: u64 = 0x100;
/// Stride between port register blocks.
pub const PORT_STRIDE: u64 = 0x80;

/// Port command list base address (low).
pub const PORT_CLB: u64 = 0x00;
/// Port command list base address (high).
pub const PORT_CLBU: u64 = 0x04;
/// Port received FIS base address (low).
pub const PORT_FB: u64 = 0x08;
/// Port received FIS base address (high).
pub const PORT_FBU: u64 = 0x0C;
/// Port interrupt status.
pub const PORT_IS: u64 = 0x10;
/// Port interrupt enable.
pub const PORT_IE: u64 = 0x14;
/// Port command and status.
pub const PORT_CMD: u64 = 0x18;
/// Port task file data.
pub const PORT_TFD: u64 = 0x20;
/// Port signature.
pub const PORT_SIG: u64 = 0x24;
/// Port SATA status.
pub const PORT_SSTS: u64 = 0x28;
/// Port SATA control.
pub const PORT_SCTL: u64 = 0x2C;
/// Port SATA error.
pub const PORT_SERR: u64 = 0x30;
/// Port SATA active (command issue bitmask).
pub const PORT_SACT: u64 = 0x34;
/// Port command issue.
pub const PORT_CI: u64 = 0x38;
/// Port notification.
pub const PORT_SNTF: u64 = 0x3C;
/// Port FIS-based switching control.
pub const PORT_FBS: u64 = 0x40;

/// GHC: enable AHCI (AE).
pub const GHC_AE: u32 = 1 << 31;
/// GHC: interrupt enable (IE).
pub const GHC_IE: u32 = 1 << 1;
/// PxCMD: start (ST).
pub const CMD_ST: u32 = 1 << 0;
/// PxCMD: spin-up device (SUD).
pub const CMD_SUD: u32 = 1 << 1;
/// PxCMD: command list override (CLO).
pub const CMD_CLO: u32 = 1 << 2;
/// PxCMD: power on device (POD).
pub const CMD_POD: u32 = 1 << 3;
/// PxCMD: FIS receive enable (FRE).
pub const CMD_FRE: u32 = 1 << 4;
/// PxTFD: error (ERR).
pub const TFD_ERR: u8 = 1 << 0;
/// PxTFD: data request (DRQ).
pub const TFD_DRQ: u8 = 1 << 3;
/// PxTFD: device ready (DRDY).
pub const TFD_DRDY: u8 = 1 << 6;
/// PxTFD: busy (BSY).
pub const TFD_BSY: u8 = 1 << 7;
/// ATA device status: error.
pub const ATA_STATUS_ERR: u8 = 0x01;
/// ATA device status: device ready.
pub const ATA_STATUS_DRDY: u8 = 0x40;
/// ATA device status: busy.
pub const ATA_STATUS_BSY: u8 = 0x80;
/// ATA error: command aborted.
pub const ATA_ERROR_ABRT: u8 = 0x04;
/// ATA error: ID not found.
pub const ATA_ERROR_IDNF: u8 = 0x10;
/// ATA error: uncorrectable data.
pub const ATA_ERROR_UNC: u8 = 0x40;

/// Port signature: ATA drive.
pub const SIG_ATA: u32 = 0x0000_0101;
/// Port signature: ATAPI drive.
pub const SIG_ATAPI: u32 = 0xEB14_0101;
/// Port signature: Enclosure management bridge.
pub const SIG_SEMB: u32 = 0xC33C_0101;
/// Port signature: Port multiplier.
pub const SIG_PM: u32 = 0x9669_0101;

/// FIS type: Register H2D.
pub const FIS_REGISTER_H2D: u8 = 0x27;
/// FIS type: Register D2H.
pub const FIS_REGISTER_D2H: u8 = 0x34;
/// FIS type: DMA setup.
pub const FIS_DMA_SETUP: u8 = 0x41;
/// FIS type: Data.
pub const FIS_DATA: u8 = 0x46;
/// FIS type: PIO setup.
pub const FIS_PIO_SETUP: u8 = 0x5F;

/// ATA command: READ DMA EXT.
pub const ATA_READ_DMA_EXT: u8 = 0x25;
/// ATA command: WRITE DMA EXT.
pub const ATA_WRITE_DMA_EXT: u8 = 0x35;
/// ATA command: FLUSH CACHE EXT.
pub const ATA_FLUSH_CACHE_EXT: u8 = 0xEA;
/// ATA command: IDENTIFY DEVICE.
pub const ATA_IDENTIFY_DEVICE: u8 = 0xEC;

/// Why an AHCI driver call failed.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum AhciError {
	/// The port index is past the model's 32 ports.
	InvalidPort,
	/// The command slot is past the 32-slot command list.
	InvalidSlot,
	/// The FIS did not carry the expected type or layout.
	BadFis,
	/// A field or geometry was invalid.
	InvalidField,
	/// The caller's buffer is too small.
	BufferTooSmall,
	/// The LBA range is past the device capacity.
	OutOfRange,
	/// The device reported busy without an error.
	Busy,
	/// The device reported an error with its ATA error byte.
	DeviceError(u8),
}

impl AhciError {
	/// Stable short code for kernel log lines and tests.
	pub fn code(self) -> &'static str {
		match self {
			AhciError::InvalidPort => "JAHCI_INVALID_PORT",
			AhciError::InvalidSlot => "JAHCI_INVALID_SLOT",
			AhciError::BadFis => "JAHCI_BAD_FIS",
			AhciError::InvalidField => "JAHCI_INVALID_FIELD",
			AhciError::BufferTooSmall => "JAHCI_BUFFER_TOO_SMALL",
			AhciError::OutOfRange => "JAHCI_OUT_OF_RANGE",
			AhciError::Busy => "JAHCI_BUSY",
			AhciError::DeviceError(_) => "JAHCI_DEVICE_ERROR",
		}
	}
}

fn get_u16(buf: &[u8], offset: usize) -> u16 {
	u16::from_le_bytes([buf[offset], buf[offset + 1]])
}

fn put_u16(buf: &mut [u8], offset: usize, value: u16) {
	buf[offset..offset + 2].copy_from_slice(&value.to_le_bytes());
}

fn get_u32(buf: &[u8], offset: usize) -> u32 {
	u32::from_le_bytes([buf[offset], buf[offset + 1], buf[offset + 2], buf[offset + 3]])
}

fn put_u32(buf: &mut [u8], offset: usize, value: u32) {
	buf[offset..offset + 4].copy_from_slice(&value.to_le_bytes());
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

fn put_u64(buf: &mut [u8], offset: usize, value: u64) {
	buf[offset..offset + 8].copy_from_slice(&value.to_le_bytes());
}

/// Parsed CAP register fields.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct Capabilities {
	/// Ports implemented (1..=32).
	pub ports: u8,
	/// 64-bit addressing supported (S64A).
	pub s64a: bool,
	/// FIS-based switching supported (FBSS).
	pub fbss: bool,
	/// Native command queuing supported (SNCQ).
	pub sncq: bool,
	/// Staggered spin-up supported (SSS).
	pub sss: bool,
}

/// Parse the 32-bit CAP register.
pub fn parse_cap(cap: u32) -> Capabilities {
	Capabilities {
		ports: ((cap & 0x1F) as u8) + 1,
		s64a: (cap >> 31) & 1 != 0,
		fbss: (cap >> 11) & 1 != 0,
		sncq: (cap >> 22) & 1 != 0,
		sss: (cap >> 19) & 1 != 0,
	}
}

/// Enable AHCI with interrupts (GHC AE and IE).
pub fn ghc_enable(interrupts: bool) -> u32 {
	GHC_AE | if interrupts { GHC_IE } else { 0 }
}

/// True when GHC has AHCI enabled.
pub fn ghc_ahci_enabled(ghc: u32) -> bool {
	ghc & GHC_AE != 0
}

/// The base offset of port `port`'s register block (0..=31).
pub fn port_base(port: u8) -> Result<u64, AhciError> {
	if port >= 32 {
		return Err(AhciError::InvalidPort);
	}
	Ok(PORT_BASE + port as u64 * PORT_STRIDE)
}

/// The port's command-issue bit for slot `slot` (0..=31).
pub fn slot_issue_bit(slot: u8) -> Result<u32, AhciError> {
	if slot >= 32 {
		return Err(AhciError::InvalidSlot);
	}
	Ok(1u32 << slot)
}

/// True when the port command register has ST and FRE set with CLO clear.
pub fn port_running(cmd: u32) -> bool {
	cmd & CMD_ST != 0 && cmd & CMD_FRE != 0 && cmd & CMD_CLO == 0
}

/// True when the port signalled a device with a working PHY (DET == 3).
pub fn port_device_present(ssts: u32) -> bool {
	ssts & 0xF == 3
}

/// True when the task file has no busy or error condition.
pub fn tfd_ready(tfd: u8) -> bool {
	tfd & TFD_BSY == 0 && tfd & TFD_ERR == 0
}

/// The Register H2D FIS (20 bytes, type 0x27) the host writes into the command
/// table.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct H2dFis {
	/// ATA command code.
	pub command: u8,
	/// Features (low in byte 3, high in byte 11).
	pub features: u16,
	/// 48-bit LBA.
	pub lba: u64,
	/// Device register (0x40 selects LBA mode).
	pub device: u8,
	/// Sector count.
	pub count: u16,
	/// Control register.
	pub control: u8,
}

impl H2dFis {
	/// Build a H2D FIS for `command`.
	pub fn new(command: u8, lba: u64, count: u16, device: u8) -> H2dFis {
		H2dFis {
			command,
			features: 0,
			lba,
			device,
			count,
			control: 0,
		}
	}

	/// Set the features field.
	pub fn with_features(mut self, features: u16) -> H2dFis {
		self.features = features;
		self
	}

	/// READ DMA EXT of `count` sectors starting at `lba`.
	pub fn read_dma_ext(lba: u64, count: u16) -> H2dFis {
		H2dFis::new(ATA_READ_DMA_EXT, lba, count, 0x40)
	}

	/// WRITE DMA EXT of `count` sectors starting at `lba`.
	pub fn write_dma_ext(lba: u64, count: u16) -> H2dFis {
		H2dFis::new(ATA_WRITE_DMA_EXT, lba, count, 0x40)
	}

	/// IDENTIFY DEVICE (one sector).
	pub fn identify_device() -> H2dFis {
		H2dFis::new(ATA_IDENTIFY_DEVICE, 0, 1, 0)
	}

	/// FLUSH CACHE EXT.
	pub fn flush_cache_ext() -> H2dFis {
		H2dFis::new(ATA_FLUSH_CACHE_EXT, 0, 0, 0x40)
	}

	/// Encode the 20-byte FIS (C bit set: command).
	pub fn encode(&self) -> [u8; FIS_SIZE] {
		let mut out = [0u8; FIS_SIZE];
		out[0] = FIS_REGISTER_H2D;
		out[1] = 1 << 7;
		out[2] = self.command;
		out[3] = (self.features & 0xFF) as u8;
		out[4] = (self.lba & 0xFF) as u8;
		out[5] = ((self.lba >> 8) & 0xFF) as u8;
		out[6] = ((self.lba >> 16) & 0xFF) as u8;
		out[7] = self.device;
		out[8] = ((self.lba >> 24) & 0xFF) as u8;
		out[9] = ((self.lba >> 32) & 0xFF) as u8;
		out[10] = ((self.lba >> 40) & 0xFF) as u8;
		out[11] = (self.features >> 8) as u8;
		out[12] = (self.count & 0xFF) as u8;
		out[13] = (self.count >> 8) as u8;
		out[15] = self.control;
		out
	}

	/// Decode a 20-byte H2D FIS, refusing another type or a missing C bit.
	pub fn decode(buf: &[u8; FIS_SIZE]) -> Result<H2dFis, AhciError> {
		if buf[0] != FIS_REGISTER_H2D || buf[1] & (1 << 7) == 0 {
			return Err(AhciError::BadFis);
		}
		let lba = (buf[4] as u64)
			| ((buf[5] as u64) << 8)
			| ((buf[6] as u64) << 16)
			| ((buf[8] as u64) << 24)
			| ((buf[9] as u64) << 32)
			| ((buf[10] as u64) << 40);
		Ok(H2dFis {
			command: buf[2],
			features: (buf[3] as u16) | ((buf[11] as u16) << 8),
			lba,
			device: buf[7],
			count: (buf[12] as u16) | ((buf[13] as u16) << 8),
			control: buf[15],
		})
	}
}

/// The Register D2H FIS (20 bytes, type 0x34) the device sends back.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct D2hFis {
	/// Interrupt bit (byte 1 bit 6).
	pub interrupt: bool,
	/// ATA device status.
	pub status: u8,
	/// ATA error byte.
	pub error: u8,
	/// LBA reflected by the device.
	pub lba: u64,
	/// Device register.
	pub device: u8,
	/// Sector count reflected by the device.
	pub count: u16,
}

impl D2hFis {
	/// A D2H completion for `status`/`error`.
	pub fn new(status: u8, error: u8, count: u16) -> D2hFis {
		D2hFis {
			interrupt: true,
			status,
			error,
			lba: 0,
			device: 0x40,
			count,
		}
	}

	/// A successful completion (DRDY, no error).
	pub fn success(count: u16) -> D2hFis {
		D2hFis::new(ATA_STATUS_DRDY, 0, count)
	}

	/// A device error completion (DRDY and ERR with `error`).
	pub fn failed(error: u8) -> D2hFis {
		D2hFis::new(ATA_STATUS_DRDY | ATA_STATUS_ERR, error, 0)
	}

	/// True when the status has neither ERR nor BSY set.
	pub fn status_ok(&self) -> bool {
		self.status & ATA_STATUS_ERR == 0 && self.status & ATA_STATUS_BSY == 0
	}

	/// Check the completion status.
	pub fn check(&self) -> Result<(), AhciError> {
		if self.status & ATA_STATUS_BSY != 0 && self.status & ATA_STATUS_ERR == 0 {
			return Err(AhciError::Busy);
		}
		if !self.status_ok() {
			return Err(AhciError::DeviceError(self.error));
		}
		Ok(())
	}

	/// Encode the 20-byte FIS.
	pub fn encode(&self) -> [u8; FIS_SIZE] {
		let mut out = [0u8; FIS_SIZE];
		out[0] = FIS_REGISTER_D2H;
		if self.interrupt {
			out[1] = 1 << 6;
		}
		out[2] = self.status;
		out[3] = self.error;
		out[4] = (self.lba & 0xFF) as u8;
		out[5] = ((self.lba >> 8) & 0xFF) as u8;
		out[6] = ((self.lba >> 16) & 0xFF) as u8;
		out[7] = self.device;
		out[8] = ((self.lba >> 24) & 0xFF) as u8;
		out[9] = ((self.lba >> 32) & 0xFF) as u8;
		out[10] = ((self.lba >> 40) & 0xFF) as u8;
		out[12] = (self.count & 0xFF) as u8;
		out[13] = (self.count >> 8) as u8;
		out
	}

	/// Decode a 20-byte D2H FIS.
	pub fn decode(buf: &[u8; FIS_SIZE]) -> Result<D2hFis, AhciError> {
		if buf[0] != FIS_REGISTER_D2H {
			return Err(AhciError::BadFis);
		}
		let lba = (buf[4] as u64)
			| ((buf[5] as u64) << 8)
			| ((buf[6] as u64) << 16)
			| ((buf[8] as u64) << 24)
			| ((buf[9] as u64) << 32)
			| ((buf[10] as u64) << 40);
		Ok(D2hFis {
			interrupt: buf[1] & (1 << 6) != 0,
			status: buf[2],
			error: buf[3],
			lba,
			device: buf[7],
			count: (buf[12] as u16) | ((buf[13] as u16) << 8),
		})
	}
}

/// One AHCI command header (32 bytes).
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct CommandHeader {
	/// DW0 low word: CFL bits 0..5 and the W bit 6.
	pub flags: u16,
	/// PRDT length in entries.
	pub prdtl: u16,
	/// PRD byte count transferred.
	pub prdbc: u32,
	/// Command table base address.
	pub ctba: u64,
}

/// Command FIS length for a Register H2D FIS (5 dwords).
pub const CFL_H2D_DWORDS: u8 = 5;

impl CommandHeader {
	/// Build a header for `cfl_dwords` FIS dwords, `prdtl` entries and a
	/// command table at `ctba`.
	pub fn new(cfl_dwords: u8, write: bool, prdtl: u16, ctba: u64) -> CommandHeader {
		let flags = ((cfl_dwords & 0x1F) as u16) | if write { 1 << 6 } else { 0 };
		CommandHeader {
			flags,
			prdtl,
			prdbc: 0,
			ctba,
		}
	}

	/// Command FIS length in dwords.
	pub fn cfl(&self) -> u8 {
		(self.flags & 0x1F) as u8
	}

	/// True for a device-to-host (write) command.
	pub fn is_write(&self) -> bool {
		self.flags & (1 << 6) != 0
	}

	/// Encode the 32-byte header.
	pub fn encode(&self) -> [u8; COMMAND_HEADER_SIZE] {
		let mut out = [0u8; COMMAND_HEADER_SIZE];
		let dw0 = (self.flags as u32) | ((self.prdtl as u32) << 16);
		put_u32(&mut out, 0, dw0);
		put_u32(&mut out, 4, self.prdbc);
		put_u32(&mut out, 8, self.ctba as u32);
		put_u32(&mut out, 12, (self.ctba >> 32) as u32);
		out
	}

	/// Decode a 32-byte header.
	pub fn decode(buf: &[u8; COMMAND_HEADER_SIZE]) -> CommandHeader {
		let dw0 = get_u32(buf, 0);
		CommandHeader {
			flags: (dw0 & 0xFFFF) as u16,
			prdtl: (dw0 >> 16) as u16,
			prdbc: get_u32(buf, 4),
			ctba: (get_u32(buf, 8) as u64) | ((get_u32(buf, 12) as u64) << 32),
		}
	}
}

/// Offset of command slot `slot`'s header from the command list base `clb`.
pub fn command_header_offset(clb: u64, slot: u8) -> Result<u64, AhciError> {
	if slot >= 32 {
		return Err(AhciError::InvalidSlot);
	}
	Ok(clb + slot as u64 * COMMAND_SLOT_STRIDE as u64)
}

/// One PRD entry (16 bytes).
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct Prd {
	/// Data base address (even, must not cross a 4 MiB boundary with its size).
	pub dba: u64,
	/// Byte count minus one (22 bits), with the I flag in bit 31 of DW3.
	pub dbc: u32,
	/// Interrupt on completion (set on the last entry).
	pub interrupt: bool,
}

impl Prd {
	/// Bytes this entry transfers.
	pub fn byte_count(&self) -> u32 {
		(self.dbc & 0x003F_FFFF) + 1
	}

	/// Encode the 16-byte entry.
	pub fn encode(&self) -> [u8; PRD_SIZE] {
		let mut out = [0u8; PRD_SIZE];
		put_u64(&mut out, 0, self.dba);
		let dw3 = (self.dbc & 0x003F_FFFF) | if self.interrupt { 1 << 31 } else { 0 };
		put_u32(&mut out, 12, dw3);
		out
	}

	/// Decode a 16-byte entry.
	pub fn decode(buf: &[u8; PRD_SIZE]) -> Prd {
		let dw3 = get_u32(buf, 12);
		Prd {
			dba: get_u64(buf, 0),
			dbc: dw3 & 0x003F_FFFF,
			interrupt: dw3 & (1 << 31) != 0,
		}
	}
}

/// Split a page-aligned (word-aligned) buffer at `base` of `len` bytes into
/// PRD entries that never cross a 4 MiB boundary, marking the last entry
/// interrupt-on-completion. Returns the entry count written into `out`.
pub fn build_prdt(base: u64, len: usize, out: &mut [Prd]) -> Result<usize, AhciError> {
	if len == 0 || base == 0 || base % 2 != 0 {
		return Err(AhciError::InvalidField);
	}
	if out.is_empty() || out.len() > MAX_PRDT_ENTRIES {
		return Err(AhciError::BufferTooSmall);
	}
	let mut offset = 0usize;
	let mut count = 0usize;
	while offset < len {
		let addr = base + offset as u64;
		let to_boundary = (PRD_4MIB_BOUNDARY - (addr % PRD_4MIB_BOUNDARY)) as usize;
		let chunk = (len - offset).min(to_boundary);
		if count >= out.len() {
			return Err(AhciError::BufferTooSmall);
		}
		let last = offset + chunk == len;
		out[count] = Prd {
			dba: addr,
			dbc: (chunk - 1) as u32,
			interrupt: last,
		};
		count += 1;
		offset += chunk;
	}
	Ok(count)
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

/// The IDENTIFY DEVICE summary.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct AtaInfo {
	/// 48-bit LBA capacity in sectors (words 100-103).
	pub lba48: u64,
	/// 28-bit LBA capacity in sectors (words 60-61).
	pub lba28: u64,
	/// True when word 83 bit 10 advertises LBA48.
	pub supports_lba48: bool,
	/// Model string bytes in ATA order (high byte first per word).
	pub model: [u8; 40],
	/// Model string length after trimming padding.
	pub model_len: u8,
}

impl AtaInfo {
	/// The model string.
	pub fn model(&self) -> &str {
		let n = (self.model_len as usize).min(self.model.len());
		core::str::from_utf8(&self.model[..n]).unwrap_or("")
	}

	/// The capacity in sectors the driver uses.
	pub fn capacity(&self) -> u64 {
		if self.supports_lba48 && self.lba48 > 0 {
			self.lba48
		}
		else if self.lba28 > 0 {
			self.lba28
		}
		else {
			self.lba48
		}
	}
}

fn identify_word(buf: &[u8; IDENTIFY_SIZE], index: usize) -> u16 {
	get_u16(buf, index * 2)
}

/// Parse a 512-byte IDENTIFY DEVICE buffer.
pub fn parse_identify_device(buf: &[u8; IDENTIFY_SIZE]) -> Result<AtaInfo, AhciError> {
	let lba28 = ((identify_word(buf, 61) as u64) << 16) | identify_word(buf, 60) as u64;
	let lba48 = ((identify_word(buf, 103) as u64) << 48)
		| ((identify_word(buf, 102) as u64) << 32)
		| ((identify_word(buf, 101) as u64) << 16)
		| identify_word(buf, 100) as u64;
	if lba48 == 0 && lba28 == 0 {
		return Err(AhciError::InvalidField);
	}
	let supports_lba48 = identify_word(buf, 83) & (1 << 10) != 0;
	let mut model = [0u8; 40];
	for i in 0..20 {
		let word = identify_word(buf, 27 + i);
		model[i * 2] = (word >> 8) as u8;
		model[i * 2 + 1] = (word & 0xFF) as u8;
	}
	let model_len = trimmed_len(&model);
	Ok(AtaInfo {
		lba48,
		lba28,
		supports_lba48,
		model,
		model_len,
	})
}

/// Build an IDENTIFY DEVICE buffer for a test or mock drive.
pub fn build_identify_device(
	lba48: u64,
	lba28: u64,
	supports_lba48: bool,
	model: &str,
	out: &mut [u8; IDENTIFY_SIZE],
) -> Result<(), AhciError> {
	if lba48 == 0 && lba28 == 0 {
		return Err(AhciError::InvalidField);
	}
	for byte in out.iter_mut() {
		*byte = 0;
	}
	put_u16(out, 60 * 2, (lba28 & 0xFFFF) as u16);
	put_u16(out, 61 * 2, (lba28 >> 16) as u16);
	put_u16(out, 100 * 2, (lba48 & 0xFFFF) as u16);
	put_u16(out, 101 * 2, ((lba48 >> 16) & 0xFFFF) as u16);
	put_u16(out, 102 * 2, ((lba48 >> 32) & 0xFFFF) as u16);
	put_u16(out, 103 * 2, ((lba48 >> 48) & 0xFFFF) as u16);
	let words = identify_word(out, 83) | if supports_lba48 { 1 << 10 } else { 0 };
	put_u16(out, 83 * 2, words);
	let bytes = model.as_bytes();
	for i in 0..20 {
		let hi = *bytes.get(i * 2).unwrap_or(&b' ');
		let lo = *bytes.get(i * 2 + 1).unwrap_or(&b' ');
		let word = ((hi as u16) << 8) | lo as u16;
		put_u16(out, (27 + i) * 2, word);
	}
	Ok(())
}

/// The transport an AHCI driver plugs in behind: a real MMIO/command-list
/// transport in the kernel, [`MockAhci`] in host tests. `issue` submits one
/// H2D FIS with its data buffer (`write` selects device-to-host direction) and
/// returns the D2H FIS.
pub trait AhciTransport {
	/// Submit one command and its data buffer.
	fn issue(&mut self, fis: &H2dFis, write: bool, data: &mut [u8]) -> Result<D2hFis, AhciError>;
}

/// A RAM-backed mock AHCI controller for host tests: one ATA disk over a
/// caller buffer of 512-byte sectors.
pub struct MockAhci<'a> {
	data: &'a mut [u8],
	capacity_lbas: u64,
	commands: u32,
	reads: u32,
	writes: u32,
	flushes: u32,
	identifys: u32,
}

impl<'a> MockAhci<'a> {
	/// Wrap a disk buffer whose length is a non-zero multiple of 512.
	pub fn new(data: &'a mut [u8]) -> Result<MockAhci<'a>, AhciError> {
		if data.is_empty() || data.len() % SECTOR_SIZE != 0 {
			return Err(AhciError::InvalidField);
		}
		let capacity_lbas = (data.len() / SECTOR_SIZE) as u64;
		Ok(MockAhci {
			data,
			capacity_lbas,
			commands: 0,
			reads: 0,
			writes: 0,
			flushes: 0,
			identifys: 0,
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

	/// Flush commands served.
	pub fn flushes(&self) -> u32 {
		self.flushes
	}

	/// Identify commands served.
	pub fn identifys(&self) -> u32 {
		self.identifys
	}

	/// Capacity in sectors.
	pub fn capacity_lbas(&self) -> u64 {
		self.capacity_lbas
	}

	/// The mock backing store (for test assertions).
	pub fn raw(&self) -> &[u8] {
		self.data
	}
}

impl<'a> AhciTransport for MockAhci<'a> {
	fn issue(&mut self, fis: &H2dFis, write: bool, data: &mut [u8]) -> Result<D2hFis, AhciError> {
		self.commands = self.commands.saturating_add(1);
		match fis.command {
			ATA_IDENTIFY_DEVICE => {
				if data.len() < SECTOR_SIZE {
					return Err(AhciError::BufferTooSmall);
				}
				let mut buf = [0u8; IDENTIFY_SIZE];
				build_identify_device(
					self.capacity_lbas,
					self.capacity_lbas.min(0x0FFF_FFFF),
					true,
					"JAWNOS SATA SSD",
					&mut buf,
				)?;
				data[..SECTOR_SIZE].copy_from_slice(&buf);
				self.identifys = self.identifys.saturating_add(1);
				Ok(D2hFis::success(1))
			}
			ATA_READ_DMA_EXT | ATA_WRITE_DMA_EXT => {
				let blocks = if fis.count == 0 { 65536u64 } else { fis.count as u64 };
				let end = match fis.lba.checked_add(blocks) {
					Some(end) => end,
					None => return Ok(D2hFis::failed(ATA_ERROR_IDNF)),
				};
				if end > self.capacity_lbas {
					return Ok(D2hFis::failed(ATA_ERROR_IDNF));
				}
				let bytes = (blocks as usize).saturating_mul(SECTOR_SIZE);
				if data.len() < bytes {
					return Err(AhciError::BufferTooSmall);
				}
				let start = (fis.lba as usize).saturating_mul(SECTOR_SIZE);
				let stop = start + bytes;
				if write {
					self.data[start..stop].copy_from_slice(&data[..bytes]);
					self.writes = self.writes.saturating_add(1);
				}
				else {
					data[..bytes].copy_from_slice(&self.data[start..stop]);
					self.reads = self.reads.saturating_add(1);
				}
				Ok(D2hFis::success(blocks as u16))
			}
			ATA_FLUSH_CACHE_EXT => {
				self.flushes = self.flushes.saturating_add(1);
				Ok(D2hFis::success(0))
			}
			_ => Ok(D2hFis::failed(ATA_ERROR_ABRT)),
		}
	}
}

/// An ATA disk behind an AHCI transport, implementing the j-block seam.
pub struct AhciDisk<T: AhciTransport> {
	transport: T,
	capacity_lbas: u64,
	info: AtaInfo,
}

impl<T: AhciTransport> AhciDisk<T> {
	/// Identify the drive on `transport` and build the disk.
	pub fn identify(mut transport: T) -> Result<AhciDisk<T>, AhciError> {
		let mut buf = [0u8; IDENTIFY_SIZE];
		let fis = H2dFis::identify_device();
		let d2h = transport.issue(&fis, false, &mut buf)?;
		d2h.check()?;
		let info = parse_identify_device(&buf)?;
		let capacity_lbas = info.capacity();
		Ok(AhciDisk {
			transport,
			capacity_lbas,
			info,
		})
	}

	/// The parsed IDENTIFY DEVICE facts.
	pub fn info(&self) -> &AtaInfo {
		&self.info
	}

	/// Capacity in 512-byte sectors.
	pub fn capacity_lbas(&self) -> u64 {
		self.capacity_lbas
	}

	/// The underlying transport.
	pub fn into_transport(self) -> T {
		self.transport
	}

	/// Read `blocks` sectors starting at `lba` into `out`.
	pub fn read_lba(&mut self, lba: u64, blocks: u16, out: &mut [u8]) -> Result<D2hFis, AhciError> {
		self.check_range(lba, blocks)?;
		if blocks == 0 || out.len() != blocks as usize * SECTOR_SIZE {
			return Err(AhciError::InvalidField);
		}
		let fis = H2dFis::read_dma_ext(lba, blocks);
		let d2h = self.transport.issue(&fis, false, out)?;
		d2h.check()?;
		Ok(d2h)
	}

	/// Write `blocks` sectors from `input` starting at `lba`.
	pub fn write_lba(&mut self, lba: u64, blocks: u16, input: &[u8]) -> Result<D2hFis, AhciError> {
		self.check_range(lba, blocks)?;
		if blocks == 0 || input.len() != blocks as usize * SECTOR_SIZE {
			return Err(AhciError::InvalidField);
		}
		if input.len() > 4096 {
			return Err(AhciError::BufferTooSmall);
		}
		let mut buffer = [0u8; 4096];
		buffer[..input.len()].copy_from_slice(input);
		let fis = H2dFis::write_dma_ext(lba, blocks);
		let d2h = self.transport.issue(&fis, true, &mut buffer[..input.len()])?;
		d2h.check()?;
		Ok(d2h)
	}

	/// FLUSH CACHE EXT: make written sectors durable.
	pub fn flush(&mut self) -> Result<(), AhciError> {
		let fis = H2dFis::flush_cache_ext();
		let d2h = self.transport.issue(&fis, false, &mut [])?;
		d2h.check()
	}

	fn check_range(&self, lba: u64, blocks: u16) -> Result<(), AhciError> {
		if blocks == 0 {
			return Err(AhciError::InvalidField);
		}
		let end = lba.checked_add(blocks as u64).ok_or(AhciError::OutOfRange)?;
		if end > self.capacity_lbas {
			return Err(AhciError::OutOfRange);
		}
		Ok(())
	}
}

fn block_error(error: AhciError) -> BlockError {
	match error {
		AhciError::OutOfRange => BlockError::OutOfRange,
		AhciError::BufferTooSmall => BlockError::Device,
		_ => BlockError::Io,
	}
}

impl<T: AhciTransport> BlockDevice for AhciDisk<T> {
	fn block_count(&self) -> usize {
		if self.capacity_lbas > usize::MAX as u64 {
			usize::MAX
		}
		else {
			self.capacity_lbas as usize
		}
	}

	fn read_block(&mut self, index: usize, output: &mut [u8; BLOCK_SIZE]) -> Result<(), BlockError> {
		if index >= self.block_count() {
			return Err(BlockError::OutOfRange);
		}
		self.read_lba(index as u64, 1, output).map_err(block_error)?;
		Ok(())
	}

	fn write_block(&mut self, index: usize, input: &[u8; BLOCK_SIZE]) -> Result<(), BlockError> {
		if index >= self.block_count() {
			return Err(BlockError::OutOfRange);
		}
		self.write_lba(index as u64, 1, input).map_err(block_error)?;
		self.flush().map_err(block_error)?;
		Ok(())
	}
}

#[cfg(test)]
mod tests {
	use super::*;

	fn identify_buf(lba48: u64, model: &str) -> [u8; IDENTIFY_SIZE] {
		let mut buf = [0u8; IDENTIFY_SIZE];
		build_identify_device(lba48, lba48.min(0x0FFF_FFFF), true, model, &mut buf).expect("identify");
		buf
	}

	#[test]
	fn registers_ports_and_links() {
		let cap: u32 = 7 | (1 << 11) | (1 << 19) | (1 << 22) | (1 << 31);
		let fields = parse_cap(cap);
		assert_eq!(fields.ports, 8);
		assert!(fields.s64a);
		assert!(fields.fbss);
		assert!(fields.sncq);
		assert!(fields.sss);
		let plain = parse_cap(0);
		assert_eq!(plain.ports, 1);
		assert!(!plain.s64a);
		assert_eq!(ghc_enable(true), GHC_AE | GHC_IE);
		assert!(ghc_ahci_enabled(ghc_enable(false)));
		assert_eq!(port_base(0), Ok(0x100));
		assert_eq!(port_base(2), Ok(0x200));
		assert_eq!(port_base(32), Err(AhciError::InvalidPort));
		assert_eq!(slot_issue_bit(0), Ok(1));
		assert_eq!(slot_issue_bit(31), Ok(1 << 31));
		assert_eq!(slot_issue_bit(32), Err(AhciError::InvalidSlot));
		assert!(port_running(CMD_ST | CMD_FRE | CMD_POD));
		assert!(!port_running(CMD_ST | CMD_FRE | CMD_CLO));
		assert!(!port_running(CMD_ST | CMD_POD));
		assert!(port_device_present(3 | (1 << 8)));
		assert!(!port_device_present(0));
		assert!(tfd_ready(TFD_DRDY));
		assert!(!tfd_ready(TFD_BSY));
		assert!(!tfd_ready(TFD_ERR));
		assert_eq!(SIG_ATA, 0x0000_0101);
		assert_eq!(SIG_ATAPI, 0xEB14_0101);
		assert_eq!(SIG_SEMB, 0xC33C_0101);
		assert_eq!(SIG_PM, 0x9669_0101);
		assert_eq!(HOST_CAP, 0x00);
		assert_eq!(PORT_CI, 0x38);
	}

	#[test]
	fn h2d_fis_encodes_and_decodes_read_write_identify() {
		let lba = 0x0000_0001_0000_0002u64;
		let read = H2dFis::read_dma_ext(lba, 8);
		let raw = read.encode();
		assert_eq!(raw[0], FIS_REGISTER_H2D);
		assert_eq!(raw[1] & (1 << 7), 1 << 7);
		assert_eq!(raw[2], ATA_READ_DMA_EXT);
		assert_eq!(raw[4], 2);
		assert_eq!(raw[5], 0);
		assert_eq!(raw[6], 0);
		assert_eq!(raw[7], 0x40);
		assert_eq!(raw[8], 0);
		assert_eq!(raw[9], 1);
		assert_eq!(raw[10], 0);
		assert_eq!(raw[12], 8);
		assert_eq!(raw[13], 0);
		let decoded = H2dFis::decode(&raw).expect("decode");
		assert_eq!(decoded, read);
		assert_eq!(decoded.lba, lba);
		assert_eq!(decoded.count, 8);
		let write = H2dFis::write_dma_ext(0x123, 1).with_features(0x4567);
		let raw = write.encode();
		assert_eq!(raw[2], ATA_WRITE_DMA_EXT);
		assert_eq!(raw[3], 0x67);
		assert_eq!(raw[11], 0x45);
		assert_eq!(H2dFis::decode(&raw).expect("decode"), write);
		let identify = H2dFis::identify_device();
		assert_eq!(identify.encode()[2], ATA_IDENTIFY_DEVICE);
		assert_eq!(identify.count, 1);
		let flush = H2dFis::flush_cache_ext();
		assert_eq!(flush.encode()[2], ATA_FLUSH_CACHE_EXT);
		assert_eq!(flush.count, 0);
		let mut bad = raw;
		bad[0] = FIS_REGISTER_D2H;
		assert_eq!(H2dFis::decode(&bad), Err(AhciError::BadFis));
		let mut no_c = H2dFis::read_dma_ext(0, 1).encode();
		no_c[1] = 0;
		assert_eq!(H2dFis::decode(&no_c), Err(AhciError::BadFis));
	}

	#[test]
	fn d2h_fis_status_and_error_decoding() {
		let ok = D2hFis::success(8);
		assert!(ok.status_ok());
		assert_eq!(ok.status, ATA_STATUS_DRDY);
		assert_eq!(ok.check(), Ok(()));
		let raw = ok.encode();
		assert_eq!(raw[0], FIS_REGISTER_D2H);
		assert_eq!(raw[1], 1 << 6);
		assert_eq!(raw[2], ATA_STATUS_DRDY);
		let decoded = D2hFis::decode(&raw).expect("decode");
		assert_eq!(decoded, ok);
		assert!(decoded.interrupt);
		assert_eq!(decoded.count, 8);
		let failed = D2hFis::failed(ATA_ERROR_IDNF);
		assert!(!failed.status_ok());
		assert_eq!(failed.check(), Err(AhciError::DeviceError(ATA_ERROR_IDNF)));
		let busy = D2hFis::new(ATA_STATUS_BSY | ATA_STATUS_DRDY, 0, 0);
		assert_eq!(busy.check(), Err(AhciError::Busy));
		let abrt = D2hFis::failed(ATA_ERROR_ABRT);
		assert_eq!(abrt.check(), Err(AhciError::DeviceError(ATA_ERROR_ABRT)));
		let mut bad = raw;
		bad[0] = FIS_REGISTER_H2D;
		assert_eq!(D2hFis::decode(&bad), Err(AhciError::BadFis));
	}

	#[test]
	fn command_header_and_prdt_entries() {
		let header = CommandHeader::new(CFL_H2D_DWORDS, true, 2, 0x0000_0004_0000_1000);
		assert_eq!(header.cfl(), 5);
		assert!(header.is_write());
		let raw = header.encode();
		assert_eq!(raw[0], CFL_H2D_DWORDS | (1 << 6));
		assert_eq!(raw[2], 2);
		assert_eq!(CommandHeader::decode(&raw), header);
		let read = CommandHeader::new(CFL_H2D_DWORDS, false, 1, 0x1000);
		assert!(!read.is_write());
		assert_eq!(command_header_offset(0x1000, 0), Ok(0x1000));
		assert_eq!(command_header_offset(0x1000, 3), Ok(0x1000 + 96));
		assert_eq!(command_header_offset(0x1000, 32), Err(AhciError::InvalidSlot));
		assert_eq!(COMMAND_TABLE_PRDT_OFFSET, 0x80);
		let prd = Prd {
			dba: 0x1000,
			dbc: 511,
			interrupt: true,
		};
		assert_eq!(prd.byte_count(), 512);
		let raw = prd.encode();
		assert_eq!(Prd::decode(&raw), prd);
		let middle = Prd {
			dba: 0x2000,
			dbc: 0,
			interrupt: false,
		};
		assert_eq!(Prd::decode(&middle.encode()), middle);
		assert!(!middle.interrupt);
	}

	#[test]
	fn prdt_splits_at_the_4mib_boundary_and_refuses_bad_input() {
		let mut entries = [Prd {
			dba: 0,
			dbc: 0,
			interrupt: false,
		}; MAX_PRDT_ENTRIES];
		// One 512-byte sector.
		let n = build_prdt(0x1000, 512, &mut entries).expect("single");
		assert_eq!(n, 1);
		assert_eq!(entries[0].dba, 0x1000);
		assert_eq!(entries[0].byte_count(), 512);
		assert!(entries[0].interrupt);
		// A buffer crossing the 4 MiB boundary splits into two entries.
		let n = build_prdt(0x003F_0000, 0x20000, &mut entries).expect("split");
		assert_eq!(n, 2);
		assert_eq!(entries[0].dba, 0x003F_0000);
		assert_eq!(entries[0].byte_count() as u64, PRD_4MIB_BOUNDARY - 0x003F_0000);
		assert!(!entries[0].interrupt);
		assert_eq!(entries[1].dba, PRD_4MIB_BOUNDARY);
		assert_eq!(entries[1].byte_count() as u64, 0x20000 - (PRD_4MIB_BOUNDARY - 0x003F_0000));
		assert!(entries[1].interrupt);
		// No entry crosses a 4 MiB boundary.
		for entry in &entries[..n] {
			let start = entry.dba % PRD_4MIB_BOUNDARY;
			assert!(start + entry.byte_count() as u64 <= PRD_4MIB_BOUNDARY);
		}
		// Three entries for a 3-boundary crossing transfer.
		let n = build_prdt(0x003F_0000, 0x41_1000, &mut entries).expect("three");
		assert_eq!(n, 3);
		assert!(entries[2].interrupt);
		assert!(!entries[0].interrupt && !entries[1].interrupt);
		// Bad inputs and a too-small table are refused.
		assert_eq!(build_prdt(0x1000, 0, &mut entries), Err(AhciError::InvalidField));
		assert_eq!(build_prdt(0, 512, &mut entries), Err(AhciError::InvalidField));
		assert_eq!(build_prdt(0x1001, 512, &mut entries), Err(AhciError::InvalidField));
		let mut one = [entries[0]; 1];
		assert_eq!(build_prdt(0x003F_0000, 0x20000, &mut one), Err(AhciError::BufferTooSmall));
		assert_eq!(build_prdt(0x1000, 512, &mut []), Err(AhciError::BufferTooSmall));
	}

	#[test]
	fn identify_device_parses_lba48_model_and_refuses_zero() {
		let buf = identify_buf(4096, "JAWNOS SATA SSD");
		let info = parse_identify_device(&buf).expect("parse");
		assert_eq!(info.lba48, 4096);
		assert_eq!(info.lba28, 4096);
		assert!(info.supports_lba48);
		assert_eq!(info.model(), "JAWNOS SATA SSD");
		assert_eq!(info.capacity(), 4096);
		// Without LBA48 the capacity falls back to LBA28.
		let mut old = [0u8; IDENTIFY_SIZE];
		build_identify_device(0, 1024, false, "OLD DISK", &mut old).expect("old");
		let old_info = parse_identify_device(&old).expect("parse old");
		assert!(!old_info.supports_lba48);
		assert_eq!(old_info.capacity(), 1024);
		assert_eq!(old_info.model(), "OLD DISK");
		// An empty IDENTIFY buffer is refused.
		let empty = [0u8; IDENTIFY_SIZE];
		assert_eq!(parse_identify_device(&empty), Err(AhciError::InvalidField));
		let mut zero = [0u8; IDENTIFY_SIZE];
		assert_eq!(build_identify_device(0, 0, true, "x", &mut zero), Err(AhciError::InvalidField));
	}

	#[test]
	fn mock_disk_reads_writes_flushes_and_refuses_out_of_range() {
		let mut backing = vec![0u8; SECTOR_SIZE * 4];
		let mut disk = AhciDisk::identify(MockAhci::new(&mut backing).expect("mock")).expect("identify");
		assert_eq!(disk.info().model(), "JAWNOS SATA SSD");
		assert_eq!(disk.capacity_lbas(), 4);
		assert_eq!(disk.block_count(), 4);
		let mut pattern = [0u8; SECTOR_SIZE];
		for (i, byte) in pattern.iter_mut().enumerate() {
			*byte = (i % 251) as u8;
		}
		disk.write_block(2, &pattern).expect("write");
		let mut read = [0u8; SECTOR_SIZE];
		disk.read_block(2, &mut read).expect("read");
		assert_eq!(read, pattern);
		assert_eq!(disk.read_block(4, &mut read), Err(BlockError::OutOfRange));
		assert_eq!(disk.write_block(4, &pattern), Err(BlockError::OutOfRange));
		assert_eq!(disk.read_lba(3, 2, &mut [0u8; 1024]), Err(AhciError::OutOfRange));
		assert_eq!(disk.read_lba(0, 1, &mut [0u8; 100]), Err(AhciError::InvalidField));
		assert_eq!(disk.write_lba(0, 0, &[]), Err(AhciError::InvalidField));
		disk.flush().expect("flush");
		let transport = disk.into_transport();
		assert_eq!(transport.identifys(), 1);
		assert_eq!(transport.writes(), 1);
		assert_eq!(transport.flushes(), 2);
		assert_eq!(transport.reads(), 1);
		assert_eq!(&transport.raw()[2 * SECTOR_SIZE..3 * SECTOR_SIZE], &pattern);
	}

	#[test]
	fn mock_rejects_unknown_commands_and_reports_device_errors() {
		let mut backing = vec![0u8; SECTOR_SIZE * 2];
		let mut transport = MockAhci::new(&mut backing).expect("mock");
		let unknown = H2dFis::new(0x99, 0, 1, 0x40);
		let d2h = transport.issue(&unknown, false, &mut []).expect("issue");
		assert_eq!(d2h.check(), Err(AhciError::DeviceError(ATA_ERROR_ABRT)));
		assert_eq!(d2h.error, ATA_ERROR_ABRT);
		// A read past the two-sector capacity reports IDNF.
		let past = H2dFis::read_dma_ext(2, 1);
		let mut data = [0u8; SECTOR_SIZE];
		let d2h = transport.issue(&past, false, &mut data).expect("issue");
		assert_eq!(d2h.check(), Err(AhciError::DeviceError(ATA_ERROR_IDNF)));
		// A multi-sector read is served in one command and counted.
		let ok = H2dFis::read_dma_ext(0, 2);
		let mut two = [0u8; SECTOR_SIZE * 2];
		let d2h = transport.issue(&ok, false, &mut two).expect("issue");
		assert_eq!(d2h.check(), Ok(()));
		assert_eq!(d2h.count, 2);
		assert_eq!(transport.reads(), 1);
		assert_eq!(transport.capacity_lbas(), 2);
		assert_eq!(transport.commands(), 3);
		assert_eq!(AhciError::OutOfRange.code(), "JAHCI_OUT_OF_RANGE");
	}
}

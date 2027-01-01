//! Kernel virtio-blk transport (`docs/j-kernel.md` Slice 2).
//!
//! Finds the legacy virtio-blk PCI function through `j-pci`, enables its I/O
//! and bus-master command bits, drives its I/O BAR with x86 port I/O through
//! the host-tested `j-virtio-blk` legacy transport, and proves the state
//! partition on the real disk: open the pre-formatted JSTATE1 image (built by
//! `scripts/j_kernel.pl --blk-image`), recover its committed record, append a
//! record, write a torn uncommitted tail after the committed region to
//! simulate a power cut, then re-read the disk and verify the committed prefix
//! survived with the torn tail discarded.
//!
//! Every value the device returns (BAR type/size, queue size, used index,
//! used element id, status byte, capacity) is validated; a malformed device
//! prints `J: virtio-blk FAIL <why>` and never panics.
use core::fmt::Write;
use crate::serial;
use crate::storage;
use j_block::{BlockDevice, BLOCK_SIZE};
use j_hal::x86;
use j_pci::{Bar, Device, PortIo};
use j_state;
use j_virtio_blk::legacy::{LegacyBlk, LegacyRegs, REG_WINDOW_MIN, VRING_BYTES};

const VIRTIO_VENDOR: u16 = 0x1af4;
const VIRTIO_BLK_LEGACY_DEVICE: u16 = 0x1001;
const PCI_COMMAND_REGISTER: u8 = 0x04;
const PCI_COMMAND_IO: u32 = 0x0001;
const PCI_COMMAND_BUS_MASTER: u32 = 0x0004;
/// Largest disk the boot check accepts (blocks), so a bogus capacity cannot
/// drive the torn-tail block index out of range.
const MAX_CHECK_BLOCKS: u64 = 1 << 20;

struct X86PortIo;

impl PortIo for X86PortIo {
	fn read_u32(&mut self, port: u16) -> u32 {
		unsafe { x86::inl(port) }
	}

	fn write_u32(&mut self, port: u16, value: u32) {
		unsafe { x86::outl(port, value) }
	}
}

struct X86LegacyRegs {
	base: u16,
}

impl LegacyRegs for X86LegacyRegs {
	fn read8(&mut self, port: u16) -> u8 {
		let _ = self.base;
		unsafe { x86::inb(port) }
	}

	fn write8(&mut self, port: u16, value: u8) {
		let _ = self.base;
		unsafe { x86::outb(port, value) }
	}

	fn read16(&mut self, port: u16) -> u16 {
		let _ = self.base;
		unsafe { x86::inw(port) }
	}

	fn write16(&mut self, port: u16, value: u16) {
		let _ = self.base;
		unsafe { x86::outw(port, value) }
	}

	fn read32(&mut self, port: u16) -> u32 {
		let _ = self.base;
		unsafe { x86::inl(port) }
	}

	fn write32(&mut self, port: u16, value: u32) {
		let _ = self.base;
		unsafe { x86::outl(port, value) }
	}
}

#[repr(align(4096))]
#[allow(dead_code)]
struct Vring([u8; VRING_BYTES]);

static mut VRING: Vring = Vring([0u8; VRING_BYTES]);

fn storage_err(error: storage::StorageError) -> &'static str {
	error.into()
}

fn find_virtio_blk(io: &mut X86PortIo) -> Option<Device> {
	let mut found: Option<Device> = None;
	j_pci::for_each(io, |device| {
		if found.is_none() && device.vendor_id == VIRTIO_VENDOR && device.device_id == VIRTIO_BLK_LEGACY_DEVICE {
			found = Some(device);
		}
	});
	found
}

/// Enable I/O decoding and bus mastering in the PCI command register.
fn enable_device(io: &mut X86PortIo, device: &Device) -> Result<(), &'static str> {
	let address = j_pci::config_address(device.bus, device.device, device.function, PCI_COMMAND_REGISTER);
	io.write_u32(j_pci::CONFIG_ADDRESS, address);
	let value = io.read_u32(j_pci::CONFIG_DATA);
	let command = (value & 0xFFFF_0000) | ((value & 0xFFFF) | PCI_COMMAND_IO | PCI_COMMAND_BUS_MASTER);
	io.write_u32(j_pci::CONFIG_ADDRESS, address);
	io.write_u32(j_pci::CONFIG_DATA, command);
	io.write_u32(j_pci::CONFIG_ADDRESS, address);
	let readback = io.read_u32(j_pci::CONFIG_DATA) & 0xFFFF;
	if readback & (PCI_COMMAND_IO | PCI_COMMAND_BUS_MASTER) != PCI_COMMAND_IO | PCI_COMMAND_BUS_MASTER {
		return Err("pci command not enabled");
	}
	Ok(())
}

/// Run the virtio-blk state-partition check when a legacy virtio-blk PCI
/// device is present; print nothing when there is no such device.
pub fn boot_if_present() {
	let mut io = X86PortIo;
	let device = match find_virtio_blk(&mut io) {
		Some(device) => device,
		None => return,
	};
	if let Err(why) = boot_check(&mut io, device) {
		let _ = writeln!(serial::Console, "J: virtio-blk FAIL {}", why);
	}
}

fn boot_check(io: &mut X86PortIo, device: Device) -> Result<(), &'static str> {
	let base = match device.bars[0] {
		Bar::Io { base, size } => {
			if base == 0 || base > 0xFFFF || size < REG_WINDOW_MIN || base + size > 0x1_0000 {
				return Err("bad i/o bar");
			}
			base as u16
		}
		_ => return Err("no legacy i/o bar"),
	};
	enable_device(io, &device)?;
	let _ = writeln!(
		serial::Console,
		"J: virtio-blk pci {:02x}:{:02x}.{} iobase={:04x}",
		device.bus, device.device, device.function, base
	);
	let vring = unsafe { core::slice::from_raw_parts_mut(core::ptr::addr_of_mut!(VRING).cast::<u8>(), VRING_BYTES) };
	let mut disk = LegacyBlk::new(base, X86LegacyRegs { base }, vring).map_err(|_| "virtio-blk init failed")?;
	let capacity = disk.capacity_sectors();
	if capacity < 8 || capacity > MAX_CHECK_BLOCKS {
		return Err("implausible device capacity");
	}
	let _ = writeln!(serial::Console, "J: virtio-blk capacity={}", capacity);
	check_state(&mut disk, capacity as usize)
}

fn check_state(disk: &mut dyn BlockDevice, blocks: usize) -> Result<(), &'static str> {
	let mount = storage::mount_state(disk).map_err(storage_err)?;
	let _ = writeln!(
		serial::Console,
		"J: virtio-blk state open formatted={} records={}",
		if mount.formatted { 1 } else { 0 },
		mount.record_count
	);
	if mount.record_count == 0 {
		return Err("state partition has no committed record");
	}
	let mut payload = [0u8; 64];
	let first = storage::recover_state_into(disk, &mut payload).map_err(storage_err)?;
	let _ = writeln!(
		serial::Console,
		"J: virtio-blk state recovered replayed={} last={}",
		first.replayed, first.last_sequence
	);
	let seq = storage::append_state(disk, b"virtio state record 2").map_err(storage_err)?;
	let _ = writeln!(serial::Console, "J: virtio-blk append sequence={}", seq);

	// Simulate a power cut on the real disk: write a torn uncommitted record
	// block immediately after the committed region (it is never committed).
	let header = j_state::header(&mut *disk).map_err(|_| "state header")?;
	let torn_block = (1 + header.committed_blocks) as usize;
	if torn_block < blocks {
		let mut torn = [0u8; BLOCK_SIZE];
		torn[0..4].copy_from_slice(b"JREC");
		torn[4] = 1;
		torn[8..16].copy_from_slice(&(seq + 1).to_le_bytes());
		disk.write_block(torn_block, &torn).map_err(|_| "write torn tail")?;
	}
	// Re-read the disk through the device: the committed prefix survives and
	// the torn tail is ignored.
	let after = storage::recover_state_into(disk, &mut payload).map_err(storage_err)?;
	let _ = writeln!(
		serial::Console,
		"J: virtio-blk verify replayed={} discarded={} last={}",
		after.replayed, after.discarded_blocks, after.last_sequence
	);
	if after.replayed != header.record_count || after.last_sequence != seq {
		return Err("powercut lost committed state");
	}
	if torn_block < blocks && after.discarded_blocks == 0 {
		return Err("torn tail not discarded");
	}
	if &payload[..after.last_payload_len] != b"virtio state record 2" {
		return Err("verify payload mismatch");
	}
	let _ = writeln!(serial::Console, "J: virtio-blk done ok");
	Ok(())
}

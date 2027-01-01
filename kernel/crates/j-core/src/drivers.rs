//! Kernel HAL hookup (`docs/j-kernel.md` Slice 3).
//!
//! Wires the boot PCI scan to the host-tested `j-drivers` HAL: every PCI
//! device the scan finds is registered (with its decoded BARs, firmware IRQ
//! line and, for a virtio function, its virtio type/class and capability
//! windows read from the 256-byte config image), then two driver-service
//! manifests are bound when two virtio block devices are present:
//!
//! - service 1 binds the first disk: its BAR0 window, its IRQ line and one DMA
//!   window;
//! - service 2 binds the second disk: its BAR0 window and a different DMA
//!   window (no IRQ).
//!
//! The check then proves on real QEMU devices that (a) each service reaches
//! its own MMIO window and is refused the other device's window, (b) a DMA
//! access outside a declared window is refused, (c) the IRQ line routes only
//! to the service granted it, and (d) unbinding service 1 revokes its grants
//! and frees the device. Every config read, BAR window, IRQ line and DMA
//! window is validated; a refused bind or malformed device prints
//! `J: drivers FAIL <why>` and never panics.
use core::fmt::Write;
use crate::serial;
use j_drivers::{DeviceClass, DeviceId, DeviceInfo, DriverManifest, Hal, HalError, VIRTIO_VENDOR};
use j_pci::{Device, PortIo};
use j_hal::x86;

const CONFIG_DWORDS: usize = 64;
const DMA_WINDOW_ONE: u64 = 0x1000_0000;
const DMA_WINDOW_TWO: u64 = 0x2000_0000;
const DMA_WINDOW_LEN: u64 = 0x10000;

struct X86PciIo;

impl PortIo for X86PciIo {
	fn read_u32(&mut self, port: u16) -> u32 {
		unsafe { x86::inl(port) }
	}

	fn write_u32(&mut self, port: u16, value: u32) {
		unsafe { x86::outl(port, value) }
	}
}

fn read_config(io: &mut X86PciIo, device: &Device) -> [u8; 256] {
	let mut config = [0u8; 256];
	let mut index = 0usize;
	while index < CONFIG_DWORDS {
		let offset = (index * 4) as u8;
		io.write_u32(
			j_pci::CONFIG_ADDRESS,
			j_pci::config_address(device.bus, device.device, device.function, offset),
		);
		let word = io.read_u32(j_pci::CONFIG_DATA);
		let at = index * 4;
		config[at..at + 4].copy_from_slice(&word.to_le_bytes());
		index += 1;
	}
	config
}

/// The device's IRQ identity: the firmware-assigned interrupt line (PCI config
/// byte 0x3C) when it is valid, otherwise a stable synthetic line derived from
/// the PCI address so each device still routes only to its own service.
fn irq_identity(config: &[u8; 256], device: &Device) -> u16 {
	let line = config[0x3C] as u16;
	if line != 0 && line != 0xFF && line != 0xFFFF {
		return line;
	}
	0x100 + ((device.bus as u16) << 8) + ((device.device as u16) << 3) + device.function as u16
}

fn manifest_for(service: u32, token: u64, id: DeviceId, irq: bool, dma_windows: &'static [(u64, u64)]) -> DriverManifest {
	DriverManifest {
		service,
		token,
		device: id,
		class: DeviceClass::Block,
		mmio_bars: &BARS,
		irq,
		dma_windows,
		clocks: &[],
		power: &[],
		virtio: true,
	}
}

static BARS: [u8; 1] = [0];
static MANIFEST_ONE_DMA: [(u64, u64); 1] = [(DMA_WINDOW_ONE, DMA_WINDOW_LEN)];
static MANIFEST_TWO_DMA: [(u64, u64); 1] = [(DMA_WINDOW_TWO, DMA_WINDOW_LEN)];

fn describe(error: HalError) -> &'static str {
	match error {
		HalError::NoSuchDevice => "no such device",
		HalError::DeviceBusy => "device busy",
		HalError::ClassMismatch => "class mismatch",
		HalError::UndeclaredWindow => "undeclared window",
		HalError::WindowOutOfRange => "window out of range",
		HalError::AccessDenied => "access denied",
		HalError::Grant(_) => "grant refused",
		HalError::InvalidDevice => "invalid device",
		HalError::TableFull => "table full",
	}
}

/// What a boot PCI scan found and registered in the HAL.
#[derive(Clone, Copy)]
pub struct Scan {
	/// The first two virtio block devices found.
	pub blocks: [DeviceId; 2],
	/// How many virtio block devices were found (0..=2).
	pub block_count: usize,
	/// The first two virtio network devices found.
	pub nets: [DeviceId; 2],
	/// How many virtio network devices were found (0..=2).
	pub net_count: usize,
	/// How many PCI devices were registered in the HAL.
	pub found: usize,
}

/// Scan PCI, read each device's 256-byte config image, classify virtio
/// devices and register every valid device in `hal`.
pub fn scan_into(hal: &mut Hal) -> Scan {
	let mut io = X86PciIo;
	let mut raw: [Option<Device>; j_drivers::MAX_DEVICES] = [None; j_drivers::MAX_DEVICES];
	let mut raw_count = 0usize;
	j_pci::for_each(&mut io, |device| {
		if raw_count < j_drivers::MAX_DEVICES {
			raw[raw_count] = Some(device);
			raw_count += 1;
		}
	});
	let mut found = 0usize;
	let mut blocks: [DeviceId; 2] = [DeviceId::new(0, 0, 0); 2];
	let mut block_count = 0usize;
	let mut nets: [DeviceId; 2] = [DeviceId::new(0, 0, 0); 2];
	let mut net_count = 0usize;
	for slot in raw.iter().flatten() {
		let device = *slot;
		let config = read_config(&mut io, &device);
		let irq = irq_identity(&config, &device);
		let virtio = if device.vendor_id == VIRTIO_VENDOR {
			j_drivers::virtio_info(&config, &device.bars).ok()
		}
		else {
			None
		};
		let info = DeviceInfo {
			id: DeviceId::new(device.bus, device.device, device.function),
			vendor_id: device.vendor_id,
			device_id: device.device_id,
			bars: device.bars,
			irq_line: irq,
			virtio,
		};
		if let Some(virtio) = info.virtio.as_ref() {
			if virtio.class == DeviceClass::Block && block_count < 2 {
				blocks[block_count] = info.id;
				block_count += 1;
			}
			if virtio.class == DeviceClass::Network && net_count < 2 {
				nets[net_count] = info.id;
				net_count += 1;
			}
		}
		if hal.register_device(info).is_ok() {
			found += 1;
		}
	}
	Scan { blocks, block_count, nets, net_count, found }
}

/// Run the HAL driver-service proof when two virtio block devices are present;
/// print nothing when they are not (a plain or storage-image boot is
/// unchanged). After the kernel-side proof, two ring-3 driver services bind
/// the same two devices through the driver syscalls (`driver_service.rs`).
pub fn boot_if_present() {
	let mut hal = Hal::new();
	let scan = scan_into(&mut hal);
	if scan.found == 0 {
		return;
	}
	// A net-only boot (the Slice 4 network service) has no block device to
	// prove; print nothing rather than a drivers failure.
	if scan.block_count == 0 {
		return;
	}
	if scan.block_count < 2 {
		let _ = writeln!(
			serial::Console,
			"J: drivers FAIL block_devices={} of {}",
			scan.block_count, scan.found
		);
		return;
	}
	if let Err(why) = run_check(&mut hal, scan.found, scan.blocks) {
		let _ = writeln!(serial::Console, "J: drivers FAIL {}", why);
		return;
	}
	match crate::driver_service::selftest() {
		Ok(()) => {
			let _ = writeln!(serial::Console, "J: drivers ring3 ok");
		}
		Err(why) => {
			let _ = writeln!(serial::Console, "J: drivers FAIL ring3 {}", why);
		}
	}
}

fn run_check(hal: &mut Hal, found: usize, block_ids: [DeviceId; 2]) -> Result<(), &'static str> {
	let _ = writeln!(serial::Console, "J: drivers devices={}", found);
	for block_id in block_ids.iter() {
		let _ = writeln!(
			serial::Console,
			"J: drivers device {:02x}:{:02x}.{} class=block",
			block_id.bus, block_id.device, block_id.function
		);
	}
	let one = block_ids[0];
	let two = block_ids[1];
	let irq_one = hal.device_irq(one);
	let manifest_one = manifest_for(1, 0xA1, one, true, &MANIFEST_ONE_DMA);
	let report_one = hal.bind(&manifest_one).map_err(|error| {
		let _ = writeln!(serial::Console, "J: drivers bind1 error {}", describe(error));
		"bind service 1"
	})?;
	let _ = writeln!(serial::Console, "J: drivers bind service=1 grants={}", report_one.grants);
	let manifest_two = manifest_for(2, 0xB2, two, false, &MANIFEST_TWO_DMA);
	let report_two = hal.bind(&manifest_two).map_err(|error| {
		let _ = writeln!(serial::Console, "J: drivers bind2 error {}", describe(error));
		"bind service 2"
	})?;
	let _ = writeln!(serial::Console, "J: drivers bind service=2 grants={}", report_two.grants);

	let (base_one, len_one) = bar_window(&hal, one)?;
	let (base_two, len_two) = bar_window(&hal, two)?;
	// Each service reaches its own BAR0 window.
	if hal.check_mmio_access(1, 0xA1, base_one, len_one).is_err() {
		return Err("service 1 own mmio denied");
	}
	if hal.check_mmio_access(2, 0xB2, base_two, len_two).is_err() {
		return Err("service 2 own mmio denied");
	}
	// Neither service can touch the other device's MMIO window.
	if hal.check_mmio_access(2, 0xB2, base_one, len_one) != Err(HalError::AccessDenied) {
		return Err("service 2 crossed into device 1 mmio");
	}
	if hal.check_mmio_access(1, 0xA1, base_two, len_two) != Err(HalError::AccessDenied) {
		return Err("service 1 crossed into device 2 mmio");
	}
	let _ = writeln!(serial::Console, "J: drivers isolation cross=denied");

	// DMA: inside the declared window is allowed, outside is refused.
	if hal.check_dma_access(1, 0xA1, DMA_WINDOW_ONE, DMA_WINDOW_LEN).is_err() {
		return Err("service 1 dma denied");
	}
	if hal.check_dma_access(1, 0xA1, DMA_WINDOW_ONE + DMA_WINDOW_LEN, 0x1000) != Err(HalError::AccessDenied) {
		return Err("service 1 dma outside allowed");
	}
	if hal.check_dma_access(2, 0xB2, DMA_WINDOW_ONE, 0x1000) != Err(HalError::AccessDenied) {
		return Err("service 2 took service 1 dma");
	}
	let _ = writeln!(serial::Console, "J: drivers dma confinement=ok");

	// IRQ routing: the line belongs only to service 1.
	if let Some(irq) = irq_one {
		if hal.irq_owner(irq) != Some(1) {
			return Err("irq not routed to service 1");
		}
		if hal.irq_owner(irq.wrapping_add(1)) == Some(2) {
			return Err("irq routed to service 2");
		}
		let _ = writeln!(serial::Console, "J: drivers irq owner=1 line={}", irq);
	}
	else {
		return Err("no irq line on device 1");
	}

	// Unbind revokes service 1's grants and frees its device.
	hal.unbind(one, 1).map_err(|_| "unbind service 1")?;
	if hal.check_mmio_access(1, 0xA1, base_one, len_one) != Err(HalError::AccessDenied) {
		return Err("revoked grant still allowed");
	}
	if hal.owner_of(one).is_some() {
		return Err("device still owned after unbind");
	}
	let _ = writeln!(serial::Console, "J: drivers unbind revoke=ok");
	let _ = writeln!(serial::Console, "J: drivers done ok");
	Ok(())
}

fn bar_window(hal: &Hal, id: DeviceId) -> Result<(u64, u64), &'static str> {
	let (base, len) = hal.bar_window_of(id, 0).ok_or("no bar0 window")?;
	// Validate the window before the access check uses it.
	if len == 0 || base.checked_add(len).is_none() {
		return Err("bad bar0 window");
	}
	Ok((base, len))
}

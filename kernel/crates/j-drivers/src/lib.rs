//! J HAL driver framework (`docs/j-kernel.md` Slice 3).
//!
//! Drivers run as unprivileged user-space services by default. A service
//! declares exactly what it needs in a [`DriverManifest`]: the PCI device it
//! binds (by address and class), the BARs whose MMIO windows it maps, whether
//! it takes the device's IRQ line, its DMA windows, and its clock and power
//! domains. [`Hal::bind`] checks every declaration against the enumerated
//! device and grants only those resources through [`j_grant::GrantTable`]; an
//! undeclared, out-of-range or already-owned resource refuses the whole bind
//! and rolls back. After binding, [`Hal`] is the authority the kernel consults
//! on each access:
//!
//! - [`Hal::check_mmio_access`] / [`Hal::check_dma_access`] permit only a
//!   window inside a grant the service itself holds, so a driver service bound
//!   to one device cannot touch another device's MMIO;
//! - [`Hal::irq_owner`] routes an IRQ line to the service that was granted it
//!   (and nobody else);
//! - [`Hal::unbind`] revokes every grant the service holds and frees the
//!   device.
//!
//! [`parse_virtio_config`] reads a 256-byte PCI config image through
//! `j-virtio-pci` and exposes the virtio device type, class and capability
//! windows for a driver manifest. No allocation; every length, window and
//! capability is bounds-checked and a malformed device image returns a
//! bounded [`HalError`] rather than panicking.
#![cfg_attr(not(test), no_std)]

use j_grant::{GrantError, GrantKind, GrantTable};
use j_pci::Bar;
use j_virtio_pci::{self, CapList, VirtioCap};

/// Devices the HAL table can describe.
pub const MAX_DEVICES: usize = 16;
/// Largest DMA window one service may declare, in bytes (1 GiB).
pub const MAX_DMA_WINDOW: u64 = 1 << 30;
/// Highest physical address the HAL accepts for a window (52-bit).
pub const MAX_PHYS_ADDR: u64 = 1 << 52;
/// Virtio vendor id.
pub const VIRTIO_VENDOR: u16 = 0x1af4;

/// Device classes the HAL recognises.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum DeviceClass {
	/// Network interface (virtio type 1).
	Network,
	/// Block device (virtio type 2).
	Block,
	/// Serial console (virtio type 3).
	Console,
	/// Input device (virtio type 18).
	Input,
	/// Any other enumerated device class, by raw type.
	Other(u32),
}

/// Map a virtio device type to a HAL device class.
pub fn class_for_virtio_type(device_type: u32) -> DeviceClass {
	match device_type {
		1 => DeviceClass::Network,
		2 => DeviceClass::Block,
		3 => DeviceClass::Console,
		18 => DeviceClass::Input,
		other => DeviceClass::Other(other),
	}
}

/// A PCI address (bus, device, function).
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct DeviceId {
	/// PCI bus.
	pub bus: u8,
	/// PCI device (slot).
	pub device: u8,
	/// PCI function.
	pub function: u8,
}

impl DeviceId {
	/// A PCI address.
	pub const fn new(bus: u8, device: u8, function: u8) -> DeviceId {
		DeviceId { bus, device, function }
	}
}

/// Bounded HAL error.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum HalError {
	/// No device is registered at that address.
	NoSuchDevice,
	/// The device is already bound to another service.
	DeviceBusy,
	/// The manifest's class does not match the device.
	ClassMismatch,
	/// The manifest asks for a BAR the device does not implement.
	UndeclaredWindow,
	/// A window, length or address is invalid (zero, overflow, above the
	/// physical limit or past the device BAR).
	WindowOutOfRange,
	/// The service's token, service id or grant does not cover this access.
	AccessDenied,
	/// The grant table refused (overlap, duplicate, full or empty window).
	Grant(GrantError),
	/// The PCI config image is not a valid virtio device.
	InvalidDevice,
	/// The HAL device table is full.
	TableFull,
}

impl From<GrantError> for HalError {
	fn from(error: GrantError) -> HalError {
		HalError::Grant(error)
	}
}

/// A virtio capability window relative to its BAR (from `j-virtio-pci`).
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct VirtioWindow {
	/// PCI BAR index (0..5).
	pub bar: u8,
	/// Byte offset inside the BAR.
	pub offset: u32,
	/// Window length.
	pub length: u32,
	/// Notify-queue multiplier (notify capability only).
	pub notify_multiplier: u32,
}

/// Parsed virtio identity and capability windows of one device.
#[derive(Clone, Copy, Debug)]
pub struct VirtioInfo {
	/// Virtio device type (1 net, 2 blk, 3 console, 18 input, ...).
	pub device_type: u32,
	/// HAL class derived from the device type.
	pub class: DeviceClass,
	/// Common configuration capability.
	pub common: Option<VirtioWindow>,
	/// Notify capability.
	pub notify: Option<VirtioWindow>,
	/// ISR status capability.
	pub isr: Option<VirtioWindow>,
	/// Device-specific configuration capability.
	pub device: Option<VirtioWindow>,
	/// Every parsed capability (raw, bounded by `j-virtio-pci`) for a modern
	/// device; `None` for a legacy-only device with no capability list.
	pub caps: Option<CapList>,
}

fn window(cap: VirtioCap) -> VirtioWindow {
	VirtioWindow {
		bar: cap.bar,
		offset: cap.offset,
		length: cap.length,
		notify_multiplier: cap.notify_multiplier,
	}
}

fn window_valid(cap: &VirtioWindow, bars: &[Bar; 6]) -> bool {
	if cap.bar >= 6 || cap.length == 0 {
		return false;
	}
	let (base, size) = match bar_window(&bars[cap.bar as usize]) {
		Some(window) => window,
		None => return false,
	};
	let end = match base.checked_add(cap.offset as u64).and_then(|v| v.checked_add(cap.length as u64)) {
		Some(end) => end,
		None => return false,
	};
	let bar_end = match base.checked_add(size) {
		Some(end) => end,
		None => return false,
	};
	cap.offset as u64 <= size && end <= bar_end
}

/// Parse a 256-byte PCI config image of a virtio device: identity, device type
/// and the common/notify/ISR/device capabilities, each checked to sit inside
/// one of the device's decoded BARs.
pub fn parse_virtio_config(config: &[u8], bars: &[Bar; 6]) -> Result<VirtioInfo, HalError> {
	if config.len() < j_virtio_pci::CONFIG_SIZE {
		return Err(HalError::InvalidDevice);
	}
	if !j_virtio_pci::is_virtio(config).map_err(|_| HalError::InvalidDevice)? {
		return Err(HalError::InvalidDevice);
	}
	let device_type = j_virtio_pci::device_type(config)
		.map_err(|_| HalError::InvalidDevice)?
		.ok_or(HalError::InvalidDevice)?;
	let caps = j_virtio_pci::parse_capabilities(config).map_err(|_| HalError::InvalidDevice)?;
	let common = caps.find(j_virtio_pci::VIRTIO_CFG_COMMON).map(window);
	let notify = caps.find(j_virtio_pci::VIRTIO_CFG_NOTIFY).map(window);
	let isr = caps.find(j_virtio_pci::VIRTIO_CFG_ISR).map(window);
	let device = caps.find(j_virtio_pci::VIRTIO_CFG_DEVICE).map(window);
	// A usable modern virtio device exposes common, notify and device config;
	// each capability must sit inside a decoded BAR.
	if common.as_ref().map(|c| window_valid(c, bars)) != Some(true)
		|| notify.as_ref().map(|c| window_valid(c, bars)) != Some(true)
		|| device.as_ref().map(|c| window_valid(c, bars)) != Some(true)
	{
		return Err(HalError::InvalidDevice);
	}
	if let Some(isr) = isr.as_ref() {
		if !window_valid(isr, bars) {
			return Err(HalError::InvalidDevice);
		}
	}
	Ok(VirtioInfo {
		device_type,
		class: class_for_virtio_type(device_type),
		common,
		notify,
		isr,
		device,
		caps: Some(caps),
	})
}

/// Classify a virtio PCI device from its config image: modern devices with a
/// capability list go through [`parse_virtio_config`]; a legacy-only device
/// (vendor 0x1af4 and a legacy device id, no capability list) is accepted
/// with its device type and class and no capability windows.
pub fn virtio_info(config: &[u8], bars: &[Bar; 6]) -> Result<VirtioInfo, HalError> {
	if config.len() < j_virtio_pci::CONFIG_SIZE {
		return Err(HalError::InvalidDevice);
	}
	if config[0] != 0xF4 || config[1] != 0x1A {
		return Err(HalError::InvalidDevice);
	}
	let device_id = u16::from_le_bytes([config[2], config[3]]);
	let device_type = j_virtio_pci::virtio_device_type(device_id).ok_or(HalError::InvalidDevice)?;
	let has_caps = config[6] & 0x10 != 0 && config[0x34] != 0;
	if has_caps {
		// A modern capability list must parse and carry the common/notify/
		// device windows; a legacy-only transitional device that merely has a
		// (non-virtio) capability list falls back to its legacy device id.
		if let Ok(info) = parse_virtio_config(config, bars) {
			return Ok(info);
		}
	}
	Ok(VirtioInfo {
		device_type,
		class: class_for_virtio_type(device_type),
		common: None,
		notify: None,
		isr: None,
		device: None,
		caps: None,
	})
}

/// What the boot PCI scan tells the HAL about one device.
#[derive(Clone, Copy, Debug)]
pub struct DeviceInfo {
	/// PCI address.
	pub id: DeviceId,
	/// PCI vendor id.
	pub vendor_id: u16,
	/// PCI device id.
	pub device_id: u16,
	/// Decoded base address registers.
	pub bars: [Bar; 6],
	/// Legacy interrupt line the firmware assigned.
	pub irq_line: u16,
	/// Virtio identity when the device is a virtio function.
	pub virtio: Option<VirtioInfo>,
}

fn bar_window(bar: &Bar) -> Option<(u64, u64)> {
	let (base, size) = match *bar {
		Bar::Io { base, size } => (base as u64, size as u64),
		Bar::Memory32 { base, size } => (base as u64, size as u64),
		Bar::Memory64 { base, size } => (base, size),
		Bar::Unimplemented => return None,
	};
	if size == 0 || base == 0 {
		return None;
	}
	let end = base.checked_add(size)?;
	if end > MAX_PHYS_ADDR {
		return None;
	}
	Some((base, size))
}

/// A service's declaration of the device and resources it needs.
#[derive(Clone, Copy, Debug)]
pub struct DriverManifest {
	/// Service id (the authority the kernel passes to the HAL on access).
	pub service: u32,
	/// Capability token the service presents on each grant check.
	pub token: u64,
	/// Device address the service binds.
	pub device: DeviceId,
	/// Device class the service expects (refuses a different class).
	pub class: DeviceClass,
	/// BAR indices whose whole windows the service maps.
	pub mmio_bars: &'static [u8],
	/// Take the device's IRQ line (routed only to this service).
	pub irq: bool,
	/// DMA windows `(base, len)` the service declares.
	pub dma_windows: &'static [(u64, u64)],
	/// Clock domain ids the service needs.
	pub clocks: &'static [u32],
	/// Power domain ids the service needs.
	pub power: &'static [u32],
	/// True when the device must be a virtio function.
	pub virtio: bool,
}

/// What [`Hal::bind`] granted.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct BindReport {
	/// Bound device.
	pub device: DeviceId,
	/// Grants issued for this service.
	pub grants: usize,
	/// The device's virtio type when it is a virtio function.
	pub virtio_type: Option<u32>,
}

#[derive(Clone, Copy, Debug)]
struct DeviceRecord {
	info: DeviceInfo,
	owner: Option<u32>,
}

/// The HAL: enumerated devices, the grant table and device ownership.
pub struct Hal {
	devices: [Option<DeviceRecord>; MAX_DEVICES],
	grants: GrantTable,
}

impl Hal {
	/// An empty HAL.
	pub const fn new() -> Hal {
		Hal { devices: [None; MAX_DEVICES], grants: GrantTable::new() }
	}

	/// Register an enumerated device. Validates the virtio identity against
	/// the device and refuses a duplicate address or a full table.
	pub fn register_device(&mut self, info: DeviceInfo) -> Result<(), HalError> {
		if let Some(virtio) = info.virtio.as_ref() {
			if info.vendor_id != VIRTIO_VENDOR || virtio.device_type == 0 {
				return Err(HalError::InvalidDevice);
			}
			if let Some(common) = virtio.common.as_ref() {
				if !window_valid(common, &info.bars) {
					return Err(HalError::InvalidDevice);
				}
			}
		}
		for slot in self.devices.iter() {
			if let Some(record) = slot {
				if record.info.id == info.id {
					return Err(HalError::DeviceBusy);
				}
			}
		}
		let slot = self.devices.iter().position(|entry| entry.is_none()).ok_or(HalError::TableFull)?;
		self.devices[slot] = Some(DeviceRecord { info, owner: None });
		Ok(())
	}

	fn find(&self, id: DeviceId) -> Option<usize> {
		self.devices.iter().position(|slot| matches!(slot, Some(record) if record.info.id == id))
	}

	/// Bind a driver service to its declared device. Every declared resource
	/// must belong to that device and be free; any refusal rolls back every
	/// grant the attempt issued, leaving the service with nothing and the
	/// device unowned. Returns what was granted.
	pub fn bind(&mut self, manifest: &DriverManifest) -> Result<BindReport, HalError> {
		let index = self.find(manifest.device).ok_or(HalError::NoSuchDevice)?;
		let info = {
			let record = self.devices[index].as_ref().ok_or(HalError::NoSuchDevice)?;
			if record.owner.is_some() {
				return Err(HalError::DeviceBusy);
			}
			if manifest.virtio && info_is_not_virtio(record.info.vendor_id) {
				return Err(HalError::ClassMismatch);
			}
			record.info
		};
		let actual_class = match info.virtio.as_ref() {
			Some(virtio) => virtio.class,
			None => return Err(HalError::ClassMismatch),
		};
		if actual_class != manifest.class {
			return Err(HalError::ClassMismatch);
		}
		if manifest.mmio_bars.len() > 6 || manifest.dma_windows.len() > j_grant::MAX_GRANTS {
			return Err(HalError::WindowOutOfRange);
		}

		let mut granted = 0usize;
		let mut result = Ok(());
		// Windows: each declared BAR index must exist on the device and be
		// wholly granted; the grant table refuses overlap with another service.
		for bar_index in manifest.mmio_bars {
			if *bar_index >= 6 {
				result = Err(HalError::WindowOutOfRange);
				break;
			}
			let (base, len) = match bar_window(&info.bars[*bar_index as usize]) {
				Some(window) => window,
				None => {
					result = Err(HalError::UndeclaredWindow);
					break;
				}
			};
			match self.grants.grant(manifest.service, manifest.token, GrantKind::Mmio { base, len }) {
				Ok(_) => granted += 1,
				Err(error) => {
					result = Err(HalError::Grant(error));
					break;
				}
			}
		}
		// The IRQ line, routed only to the granting service.
		if result.is_ok() && manifest.irq {
			if info.irq_line == 0 || info.irq_line == 0xFFFF {
				result = Err(HalError::UndeclaredWindow);
			}
			else {
				match self.grants.grant(manifest.service, manifest.token, GrantKind::Irq(info.irq_line)) {
					Ok(_) => granted += 1,
					Err(error) => result = Err(HalError::Grant(error)),
				}
			}
		}
		// DMA windows: validated, bounded and non-overlapping.
		if result.is_ok() {
			for (base, len) in manifest.dma_windows.iter().copied() {
				let end = match base.checked_add(len) {
					Some(end) => end,
					None => {
						result = Err(HalError::WindowOutOfRange);
						break;
					}
				};
				if len == 0 || len > MAX_DMA_WINDOW || base == 0 || end > MAX_PHYS_ADDR {
					result = Err(HalError::WindowOutOfRange);
					break;
				}
				match self.grants.grant(manifest.service, manifest.token, GrantKind::Dma { base, len }) {
					Ok(_) => granted += 1,
					Err(error) => {
						result = Err(HalError::Grant(error));
						break;
					}
				}
			}
		}
		// Clock and power domains.
		if result.is_ok() {
			for clock in manifest.clocks.iter().copied() {
				match self.grants.grant(manifest.service, manifest.token, GrantKind::Clock(clock)) {
					Ok(_) => granted += 1,
					Err(error) => {
						result = Err(HalError::Grant(error));
						break;
					}
				}
			}
		}
		if result.is_ok() {
			for power in manifest.power.iter().copied() {
				match self.grants.grant(manifest.service, manifest.token, GrantKind::Power(power)) {
					Ok(_) => granted += 1,
					Err(error) => {
						result = Err(HalError::Grant(error));
						break;
					}
				}
			}
		}
		if let Err(error) = result {
			// Roll back every grant this attempt issued for the service.
			let _ = self.grants.revoke_service(manifest.service);
			return Err(error);
		}
		if let Some(record) = self.devices[index].as_mut() {
			record.owner = Some(manifest.service);
		}
		Ok(BindReport {
			device: manifest.device,
			grants: granted,
			virtio_type: info.virtio.as_ref().map(|virtio| virtio.device_type),
		})
	}

	/// Owner service of a device, if bound.
	pub fn owner_of(&self, id: DeviceId) -> Option<u32> {
		self.find(id).and_then(|slot| self.devices[slot].as_ref()).and_then(|record| record.owner)
	}

	/// The device's IRQ line identity, when the device is registered.
	pub fn device_irq(&self, id: DeviceId) -> Option<u16> {
		self.find(id).and_then(|slot| self.devices[slot].as_ref()).map(|record| record.info.irq_line)
	}

	/// One decoded BAR window `(base, len)` of a registered device.
	pub fn bar_window_of(&self, id: DeviceId, index: usize) -> Option<(u64, u64)> {
		if index >= 6 {
			return None;
		}
		self.find(id)
			.and_then(|slot| self.devices[slot].as_ref())
			.and_then(|record| bar_window(&record.info.bars[index]))
	}

	/// Unbind the service that owns `id`, revoking every grant it holds.
	pub fn unbind(&mut self, id: DeviceId, service: u32) -> Result<(), HalError> {
		let index = self.find(id).ok_or(HalError::NoSuchDevice)?;
		{
			let record = self.devices[index].as_ref().ok_or(HalError::NoSuchDevice)?;
			if record.owner != Some(service) {
				return Err(HalError::AccessDenied);
			}
		}
		if self.grants.service_count(service) > 0 {
			self.grants.revoke_service(service)?;
		}
		if let Some(record) = self.devices[index].as_mut() {
			record.owner = None;
		}
		Ok(())
	}

	/// May `service` (presenting `token`) access the MMIO window `[base,
	/// base + len)`? Only a window wholly inside the service's own grant is
	/// permitted, so a driver bound to one device cannot touch another's BAR.
	pub fn check_mmio_access(&self, service: u32, token: u64, base: u64, len: u64) -> Result<(), HalError> {
		if len == 0 {
			return Err(HalError::WindowOutOfRange);
		}
		if base.checked_add(len).map(|end| end > MAX_PHYS_ADDR).unwrap_or(true) {
			return Err(HalError::WindowOutOfRange);
		}
		if self.grants.permit(service, token, GrantKind::Mmio { base, len }) {
			Ok(())
		}
		else {
			Err(HalError::AccessDenied)
		}
	}

	/// May `service` (presenting `token`) DMA to `[base, base + len)`?
	pub fn check_dma_access(&self, service: u32, token: u64, base: u64, len: u64) -> Result<(), HalError> {
		if len == 0 {
			return Err(HalError::WindowOutOfRange);
		}
		if base.checked_add(len).map(|end| end > MAX_PHYS_ADDR).unwrap_or(true) {
			return Err(HalError::WindowOutOfRange);
		}
		if self.grants.permit(service, token, GrantKind::Dma { base, len }) {
			Ok(())
		}
		else {
			Err(HalError::AccessDenied)
		}
	}

	/// Which service owns `irq`? `None` when no service was granted that line.
	pub fn irq_owner(&self, irq: u16) -> Option<u32> {
		let mut found: Option<u32> = None;
		self.grants.for_each(|grant| {
			if let GrantKind::Irq(line) = grant.kind {
				if line == irq {
					found = Some(grant.service);
				}
			}
		});
		found
	}

	/// Live grants, for accounting and audit.
	pub fn grants(&self) -> &GrantTable {
		&self.grants
	}
}

fn info_is_not_virtio(vendor_id: u16) -> bool {
	vendor_id != VIRTIO_VENDOR
}

impl Default for Hal {
	fn default() -> Hal {
		Hal::new()
	}
}

#[cfg(test)]
mod tests {
	use super::*;

	const A: DeviceId = DeviceId::new(0, 2, 0);
	const B: DeviceId = DeviceId::new(0, 4, 0);

	fn virtio_blk_config() -> [u8; 256] {
		let mut config = [0u8; 256];
		config[0] = 0xF4; // vendor 0x1af4
		config[1] = 0x1A;
		config[2] = 0x42; // device 0x1042 (modern virtio-blk)
		config[3] = 0x10;
		config[5] = 0x00;
		config[6] = 0x10; // status: capabilities list
		config[0x34] = 0x40; // capability pointer
		let caps: [(u8, u8, u32, u32); 4] = [
			(1, 1, 0x1000, 0x1000), // common config in BAR1
			(2, 1, 0x3000, 0x1000), // notify
			(3, 1, 0x4000, 0x1000), // isr
			(4, 1, 0x2000, 0x1000), // device config
		];
		for (i, (cfg_type, bar, offset, length)) in caps.iter().enumerate() {
			let at = 0x40 + i * 16;
			config[at] = 0x09; // vendor-specific capability
			config[at + 1] = if i + 1 < caps.len() { (at + 16) as u8 } else { 0 };
			config[at + 2] = 16; // cap length
			config[at + 3] = *cfg_type;
			config[at + 4] = *bar;
			config[at + 8..at + 12].copy_from_slice(&offset.to_le_bytes());
			config[at + 12..at + 16].copy_from_slice(&length.to_le_bytes());
		}
		config
	}

	fn bars_for_mmio(bases: [(u64, u64); 6]) -> [Bar; 6] {
		let mut bars = [Bar::Unimplemented; 6];
		for (i, (base, size)) in bases.iter().enumerate() {
			bars[i] = if *size == 0 {
				Bar::Unimplemented
			}
			else if *base > 0xFFFF_FFFF {
				Bar::Memory64 { base: *base, size: *size }
			}
			else {
				Bar::Memory32 { base: *base as u32, size: *size as u32 }
			};
		}
		bars
	}

	fn virtio_blk_device(id: DeviceId, bar0: u64, bar1: u64) -> DeviceInfo {
		let bars = bars_for_mmio([(bar0, 0x1000), (bar1, 0x10000), (0, 0), (0, 0), (0, 0), (0, 0)]);
		let config = virtio_blk_config();
		let virtio = parse_virtio_config(&config, &bars).unwrap();
		DeviceInfo { id, vendor_id: VIRTIO_VENDOR, device_id: 0x1042, bars, irq_line: 11, virtio: Some(virtio) }
	}

	fn blk_manifest(service: u32, token: u64, device: DeviceId) -> DriverManifest {
		DriverManifest {
			service,
			token,
			device,
			class: DeviceClass::Block,
			mmio_bars: &[0, 1],
			irq: true,
			dma_windows: &[(0x1000_0000, 0x10000)],
			clocks: &[1],
			power: &[2],
			virtio: true,
		}
	}

	#[test]
	fn virtio_config_parses_identity_and_windows() {
		let config = virtio_blk_config();
		let bars = bars_for_mmio([(0xFE00_0000, 0x1000), (0xFE10_0000, 0x10000), (0, 0), (0, 0), (0, 0), (0, 0)]);
		let info = parse_virtio_config(&config, &bars).unwrap();
		assert_eq!(info.device_type, 2);
		assert_eq!(info.class, DeviceClass::Block);
		let common = info.common.unwrap();
		assert_eq!(common.bar, 1);
		assert_eq!(common.offset, 0x1000);
		let notify = info.notify.unwrap();
		assert_eq!(notify.offset, 0x3000);
		let device = info.device.unwrap();
		assert_eq!(device.offset, 0x2000);
		assert!(info.isr.is_some());
		// Class mapping.
		assert_eq!(class_for_virtio_type(1), DeviceClass::Network);
		assert_eq!(class_for_virtio_type(18), DeviceClass::Input);
		assert_eq!(class_for_virtio_type(3), DeviceClass::Console);
		assert_eq!(class_for_virtio_type(99), DeviceClass::Other(99));
	}

	#[test]
	fn legacy_virtio_config_is_classified_without_caps() {
		let mut config = [0u8; 256];
		config[0] = 0xF4;
		config[1] = 0x1A;
		config[2] = 0x01; // legacy virtio-blk id 0x1001
		config[3] = 0x10;
		let bars = bars_for_mmio([(0xC000, 0x20), (0, 0), (0, 0), (0, 0), (0, 0), (0, 0)]);
		let info = virtio_info(&config, &bars).unwrap();
		assert_eq!(info.device_type, 2);
		assert_eq!(info.class, DeviceClass::Block);
		assert!(info.caps.is_none());
		// A non-virtio vendor is refused.
		let mut bad = config;
		bad[0] = 0x00;
		assert_eq!(virtio_info(&bad, &bars).err(), Some(HalError::InvalidDevice));
	}

	#[test]
	fn malformed_config_and_windows_are_refused() {
		// Too short or not virtio.
		assert_eq!(parse_virtio_config(&[0u8; 128], &[Bar::Unimplemented; 6]).err(), Some(HalError::InvalidDevice));
		let config = virtio_blk_config();
		let bars = bars_for_mmio([(0xFE00_0000, 0x1000), (0xFE10_0000, 0x10000), (0, 0), (0, 0), (0, 0), (0, 0)]);
		let mut bad = config;
		bad[0] = 0x00; // vendor no longer virtio
		assert_eq!(parse_virtio_config(&bad, &bars).err(), Some(HalError::InvalidDevice));
		// A capability pointing outside its BAR is refused.
		let mut bad = config;
		bad[0x40 + 8..0x40 + 12].copy_from_slice(&0x20_0000u32.to_le_bytes());
		assert_eq!(parse_virtio_config(&bad, &bars).err(), Some(HalError::InvalidDevice));
		// A capability on an unimplemented BAR is refused.
		let mut bad = config;
		bad[0x40 + 4] = 5;
		assert_eq!(parse_virtio_config(&bad, &bars).err(), Some(HalError::InvalidDevice));
	}

	#[test]
	fn bind_grants_declared_resources_and_routes_them() {
		let mut hal = Hal::new();
		hal.register_device(virtio_blk_device(A, 0xFE00_0000, 0xFE10_0000)).unwrap();
		let manifest = blk_manifest(1, 0xA1, A);
		let report = hal.bind(&manifest).unwrap();
		assert_eq!(report.device, A);
		assert_eq!(report.virtio_type, Some(2));
		// 2 MMIO bars + IRQ + DMA + clock + power = 6 grants.
		assert_eq!(report.grants, 6);
		assert_eq!(hal.grants().service_count(1), 6);
		assert_eq!(hal.owner_of(A), Some(1));
		// The owner passes its own bounds and fails outside them.
		assert_eq!(hal.check_mmio_access(1, 0xA1, 0xFE00_0000, 0x1000), Ok(()));
		assert_eq!(hal.check_mmio_access(1, 0xA1, 0xFE10_1000, 0x1000), Ok(()));
		assert_eq!(hal.check_mmio_access(1, 0xA1, 0xFE10_0000, 0x10001), Err(HalError::AccessDenied));
		assert_eq!(hal.check_mmio_access(1, 0xA2, 0xFE00_0000, 0x1000), Err(HalError::AccessDenied));
		assert_eq!(hal.check_dma_access(1, 0xA1, 0x1000_0000, 0x1000), Ok(()));
		assert_eq!(hal.check_dma_access(1, 0xA1, 0x1000_0000, 0x10001), Err(HalError::AccessDenied));
		assert_eq!(hal.irq_owner(11), Some(1));
		assert_eq!(hal.irq_owner(12), None);
		// Binding the same device to another service is refused.
		let other = blk_manifest(2, 0xB1, A);
		assert_eq!(hal.bind(&other), Err(HalError::DeviceBusy));
		// Unbind revokes everything and frees the device.
		assert_eq!(hal.unbind(A, 2), Err(HalError::AccessDenied));
		hal.unbind(A, 1).unwrap();
		assert_eq!(hal.owner_of(A), None);
		assert_eq!(hal.grants().active_count(), 0);
		assert_eq!(hal.irq_owner(11), None);
		assert_eq!(hal.check_mmio_access(1, 0xA1, 0xFE00_0000, 0x1000), Err(HalError::AccessDenied));
	}

	fn blk_device_with_irq(id: DeviceId, bar0: u64, bar1: u64, irq_line: u16) -> DeviceInfo {
		let mut device = virtio_blk_device(id, bar0, bar1);
		device.irq_line = irq_line;
		device
	}

	#[test]
	fn driver_service_cannot_touch_another_devices_mmio() {
		let mut hal = Hal::new();
		hal.register_device(virtio_blk_device(A, 0xFE00_0000, 0xFE10_0000)).unwrap();
		hal.register_device(blk_device_with_irq(B, 0xFD00_0000, 0xFD10_0000, 12)).unwrap();
		let m1 = blk_manifest(1, 0xA1, A);
		let mut m2 = blk_manifest(2, 0xB1, B);
		// Different DMA window, different clock/power domain so both bind.
		m2.dma_windows = &[(0x2000_0000, 0x10000)];
		m2.clocks = &[3];
		m2.power = &[4];
		hal.bind(&m1).unwrap();
		hal.bind(&m2).unwrap();
		// Service 2 reaches its own BAR but not device A's BAR.
		assert_eq!(hal.check_mmio_access(2, 0xB1, 0xFD00_0000, 0x1000), Ok(()));
		assert_eq!(hal.check_mmio_access(2, 0xB1, 0xFE00_0000, 0x1000), Err(HalError::AccessDenied));
		assert_eq!(hal.check_mmio_access(2, 0xB1, 0xFE00_0000, 0x10), Err(HalError::AccessDenied));
		// Service 1 cannot touch B either.
		assert_eq!(hal.check_mmio_access(1, 0xA1, 0xFD00_0000, 0x1000), Err(HalError::AccessDenied));
		// Service 2 cannot reach A's DMA window, and vice versa.
		assert_eq!(hal.check_dma_access(2, 0xB1, 0x1000_0000, 0x1000), Err(HalError::AccessDenied));
		assert_eq!(hal.check_dma_access(1, 0xA1, 0x2000_0000, 0x1000), Err(HalError::AccessDenied));
		// IRQ 11 belongs to A's owner only.
		assert_eq!(hal.irq_owner(11), Some(1));
	}

	#[test]
	fn undeclared_bar_class_and_rollback_refusals() {
		let mut hal = Hal::new();
		hal.register_device(virtio_blk_device(A, 0xFE00_0000, 0xFE10_0000)).unwrap();
		// Declaring an unimplemented BAR is refused and leaves no grant behind.
		let mut manifest = blk_manifest(1, 0xA1, A);
		manifest.mmio_bars = &[0, 3];
		assert_eq!(hal.bind(&manifest), Err(HalError::UndeclaredWindow));
		assert_eq!(hal.grants().active_count(), 0);
		// A BAR index above 5 is out of range.
		let mut manifest = blk_manifest(1, 0xA1, A);
		manifest.mmio_bars = &[6];
		assert_eq!(hal.bind(&manifest), Err(HalError::WindowOutOfRange));
		// A class mismatch is refused.
		let mut manifest = blk_manifest(1, 0xA1, A);
		manifest.class = DeviceClass::Network;
		assert_eq!(hal.bind(&manifest), Err(HalError::ClassMismatch));
		// A DMA window that overflows or is too large is refused.
		let mut manifest = blk_manifest(1, 0xA1, A);
		manifest.dma_windows = &[(0xFFFF_FFFF_FFFF_F000, 0x2000)];
		assert_eq!(hal.bind(&manifest), Err(HalError::WindowOutOfRange));
		let mut manifest = blk_manifest(1, 0xA1, A);
		manifest.dma_windows = &[(0x1000_0000, MAX_DMA_WINDOW + 1)];
		assert_eq!(hal.bind(&manifest), Err(HalError::WindowOutOfRange));
		assert_eq!(hal.grants().active_count(), 0);
		// A duplicate clock domain already held elsewhere fails the whole bind.
		hal.register_device(blk_device_with_irq(B, 0xFD00_0000, 0xFD10_0000, 12)).unwrap();
		let mut m1 = blk_manifest(1, 0xA1, A);
		m1.clocks = &[7];
		hal.bind(&m1).unwrap();
		let mut m2 = blk_manifest(2, 0xB1, B);
		m2.clocks = &[7];
		m2.dma_windows = &[(0x2000_0000, 0x10000)];
		m2.power = &[4];
		assert_eq!(hal.bind(&m2), Err(HalError::Grant(GrantError::AlreadyGranted)));
		// Rollback left service 2 with no grants and B unowned.
		assert_eq!(hal.grants().service_count(2), 0);
		assert_eq!(hal.owner_of(B), None);
		// A non-virtio device cannot satisfy a virtio manifest.
		let plain = DeviceInfo {
			id: DeviceId::new(0, 9, 0),
			vendor_id: 0x8086,
			device_id: 0x100E,
			bars: bars_for_mmio([(0xFC00_0000, 0x1000), (0, 0), (0, 0), (0, 0), (0, 0), (0, 0)]),
			irq_line: 11,
			virtio: None,
		};
		hal.register_device(plain).unwrap();
		let manifest = blk_manifest(3, 0xC1, DeviceId::new(0, 9, 0));
		assert_eq!(hal.bind(&manifest), Err(HalError::ClassMismatch));
	}

	#[test]
	fn register_refuses_duplicates_bad_virtio_and_full_table() {
		let mut hal = Hal::new();
		hal.register_device(virtio_blk_device(A, 0xFE00_0000, 0xFE10_0000)).unwrap();
		assert_eq!(hal.register_device(virtio_blk_device(A, 0xFE00_0000, 0x10000)), Err(HalError::DeviceBusy));
		// A non-virtio vendor with a virtio record is refused.
		let mut bogus = virtio_blk_device(B, 0xFD00_0000, 0xFD10_0000);
		bogus.vendor_id = 0x8086;
		assert_eq!(hal.register_device(bogus), Err(HalError::InvalidDevice));
		// Fill the table and refuse the next device.
		for i in 1..MAX_DEVICES {
			let id = DeviceId::new(0, 64 + i as u8, 0);
			hal.register_device(virtio_blk_device(id, 0xFE00_0000, 0xFE10_0000)).unwrap();
		}
		let overflow = DeviceId::new(0, 99, 0);
		assert_eq!(hal.register_device(virtio_blk_device(overflow, 0xFE00_0000, 0xFE10_0000)), Err(HalError::TableFull));
	}
}

//! J virtio PCI capability parser (docs/j-kernel.md parallel slice 3d).
//!
//! Parses a 256-byte PCI configuration image for a virtio device: vendor
//! 0x1AF4, PCI device id to virtio device type, and the vendor-specific
//! capability list (cfg_type, bar, offset, length, notify multiplier) into a
//! bounded, allocation-free CapList.
#![cfg_attr(not(test), no_std)]

pub const VIRTIO_VENDOR: u16 = 0x1af4;
pub const CAP_VENDOR: u8 = 0x09;
pub const PCI_STATUS_CAPABILITIES: u16 = 0x0010;
pub const PCI_CAP_POINTER: usize = 0x34;
pub const CONFIG_SIZE: usize = 256;
pub const MAX_CAPS: usize = 8;
const MAX_CAP_STEPS: usize = 64;

pub const VIRTIO_CFG_COMMON: u8 = 1;
pub const VIRTIO_CFG_NOTIFY: u8 = 2;
pub const VIRTIO_CFG_ISR: u8 = 3;
pub const VIRTIO_CFG_DEVICE: u8 = 4;
pub const VIRTIO_CFG_PCI: u8 = 5;
pub const VIRTIO_CFG_SHARED_MEMORY: u8 = 8;
pub const VIRTIO_CFG_VENDOR: u8 = 9;

/// A virtio-PCI parse failure; bounded so the kernel can print it.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum VirtioPciError {
	/// The config image is shorter than 256 bytes.
	TooSmall,
	/// Vendor is not 0x1AF4.
	NotVirtio,
	/// Capability pointer is unaligned, out of range or below 0x40.
	BadCapabilityPointer,
	/// More than MAX_CAPS vendor capabilities were found.
	TooManyCaps,
	/// The capability chain loops instead of terminating.
	CapabilityLoop,
	/// A vendor capability is shorter than its 16-byte base fields.
	BadCapability,
}

/// One parsed virtio vendor capability.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct VirtioCap {
	pub cfg_type: u8,
	pub bar: u8,
	pub offset: u32,
	pub length: u32,
	pub notify_multiplier: u32,
}

/// A bounded list of virtio capabilities.
#[derive(Debug, Clone, Copy)]
pub struct CapList {
	caps: [VirtioCap; MAX_CAPS],
	len: usize,
}

impl CapList {
	/// Number of capabilities found.
	pub fn len(&self) -> usize {
		self.len
	}

	/// Whether no virtio capability was found.
	pub fn is_empty(&self) -> bool {
		self.len == 0
	}

	/// Read one capability by index.
	pub fn get(&self, index: usize) -> Option<VirtioCap> {
		if index < self.len { Some(self.caps[index]) } else { None }
	}

	/// Find the first capability of `cfg_type`.
	pub fn find(&self, cfg_type: u8) -> Option<VirtioCap> {
		for index in 0..self.len {
			if self.caps[index].cfg_type == cfg_type {
				return Some(self.caps[index]);
			}
		}
		None
	}
}

fn read_u16(config: &[u8], offset: usize) -> u16 {
	u16::from_le_bytes([config[offset], config[offset + 1]])
}

fn read_u32(config: &[u8], offset: usize) -> u32 {
	u32::from_le_bytes([config[offset], config[offset + 1], config[offset + 2], config[offset + 3]])
}

/// Map a PCI device id to the virtio device type (modern 0x1040..0x107F and
/// the legacy ids).
pub fn virtio_device_type(pci_device_id: u16) -> Option<u32> {
	match pci_device_id {
		0x1000 => Some(1),
		0x1001 => Some(2),
		0x1002 => Some(5),
		0x1003 => Some(3),
		0x1004 => Some(8),
		0x1005 => Some(4),
		0x1009 => Some(9),
		0x1040..=0x107f => Some((pci_device_id - 0x1040) as u32),
		_ => None,
	}
}

/// Whether a 256-byte config image carries the virtio vendor id.
pub fn is_virtio(config: &[u8]) -> Result<bool, VirtioPciError> {
	if config.len() < CONFIG_SIZE {
		return Err(VirtioPciError::TooSmall);
	}
	Ok(read_u16(config, 0x00) == VIRTIO_VENDOR)
}

/// The virtio device type from a config image; `None` for an unknown id.
pub fn device_type(config: &[u8]) -> Result<Option<u32>, VirtioPciError> {
	if config.len() < CONFIG_SIZE {
		return Err(VirtioPciError::TooSmall);
	}
	if read_u16(config, 0x00) != VIRTIO_VENDOR {
		return Err(VirtioPciError::NotVirtio);
	}
	Ok(virtio_device_type(read_u16(config, 0x02)))
}

/// The capability-list pointer, or 0 when the device has no capabilities.
pub fn capability_pointer(config: &[u8]) -> Result<u8, VirtioPciError> {
	if config.len() < CONFIG_SIZE {
		return Err(VirtioPciError::TooSmall);
	}
	if read_u16(config, 0x06) & PCI_STATUS_CAPABILITIES == 0 {
		return Ok(0);
	}
	let pointer = config[PCI_CAP_POINTER];
	if pointer == 0 {
		return Ok(0);
	}
	let pointer_usize = pointer as usize;
	if pointer_usize < 0x40 || pointer_usize + 2 > CONFIG_SIZE || pointer % 4 != 0 {
		return Err(VirtioPciError::BadCapabilityPointer);
	}
	Ok(pointer)
}

/// Walk the capability list and collect the virtio vendor capabilities.
pub fn parse_capabilities(config: &[u8]) -> Result<CapList, VirtioPciError> {
	if config.len() < CONFIG_SIZE {
		return Err(VirtioPciError::TooSmall);
	}
	let mut list = CapList {
		caps: [VirtioCap { cfg_type: 0, bar: 0, offset: 0, length: 0, notify_multiplier: 0 }; MAX_CAPS],
		len: 0,
	};
	let start = capability_pointer(config)?;
	if start == 0 {
		return Ok(list);
	}
	let mut pointer = start as usize;
	let mut steps = 0usize;
	loop {
		if steps >= MAX_CAP_STEPS {
			return Err(VirtioPciError::CapabilityLoop);
		}
		steps += 1;
		if pointer + 2 > CONFIG_SIZE {
			return Err(VirtioPciError::BadCapabilityPointer);
		}
		let id = config[pointer];
		let next = config[pointer + 1];
		if id == CAP_VENDOR {
			if pointer + 16 > CONFIG_SIZE {
				return Err(VirtioPciError::BadCapability);
			}
			let cfg_type = config[pointer + 3];
			let bar = config[pointer + 4];
			let offset = read_u32(config, pointer + 8);
			let length = read_u32(config, pointer + 12);
			let notify_multiplier = if pointer + 20 <= CONFIG_SIZE {
				read_u32(config, pointer + 16)
			} else {
				0
			};
			if list.len >= MAX_CAPS {
				return Err(VirtioPciError::TooManyCaps);
			}
			list.caps[list.len] = VirtioCap { cfg_type, bar, offset, length, notify_multiplier };
			list.len += 1;
		}
		if next == 0 {
			break;
		}
		let next_usize = next as usize;
		if next_usize < 0x40 || next_usize + 2 > CONFIG_SIZE || next_usize % 4 != 0 {
			return Err(VirtioPciError::BadCapabilityPointer);
		}
		if next_usize == pointer {
			return Err(VirtioPciError::CapabilityLoop);
		}
		pointer = next_usize;
	}
	Ok(list)
}

#[cfg(test)]
mod tests {
	use super::*;

	fn base_config(vendor: u16, device: u16) -> [u8; CONFIG_SIZE] {
		let mut config = [0u8; CONFIG_SIZE];
		config[0..2].copy_from_slice(&vendor.to_le_bytes());
		config[2..4].copy_from_slice(&device.to_le_bytes());
		config[0x06] = 0x10;
		config[PCI_CAP_POINTER] = 0x40;
		config
	}

	#[allow(clippy::too_many_arguments)]
	fn put_cap(
		config: &mut [u8; CONFIG_SIZE],
		pointer: usize,
		id: u8,
		next: u8,
		cfg_type: u8,
		bar: u8,
		offset: u32,
		length: u32,
		multiplier: u32,
	) {
		config[pointer] = id;
		config[pointer + 1] = next;
		config[pointer + 2] = 20;
		config[pointer + 3] = cfg_type;
		config[pointer + 4] = bar;
		config[pointer + 8..pointer + 12].copy_from_slice(&offset.to_le_bytes());
		config[pointer + 12..pointer + 16].copy_from_slice(&length.to_le_bytes());
		config[pointer + 16..pointer + 20].copy_from_slice(&multiplier.to_le_bytes());
	}

	#[test]
	fn modern_and_legacy_device_types() {
		assert_eq!(virtio_device_type(0x1041), Some(1));
		assert_eq!(virtio_device_type(0x1042), Some(2));
		assert_eq!(virtio_device_type(0x1044), Some(4));
		assert_eq!(virtio_device_type(0x1000), Some(1));
		assert_eq!(virtio_device_type(0x1001), Some(2));
		assert_eq!(virtio_device_type(0x1002), Some(5));
		assert_eq!(virtio_device_type(0x1003), Some(3));
		assert_eq!(virtio_device_type(0x1004), Some(8));
		assert_eq!(virtio_device_type(0x1005), Some(4));
		assert_eq!(virtio_device_type(0x1009), Some(9));
		assert_eq!(virtio_device_type(0x9999), None);
	}

	#[test]
	fn config_without_virtio_vendor_is_not_virtio() {
		let other = base_config(0x8086, 0x1041);
		assert_eq!(is_virtio(&other).unwrap(), false);
		assert_eq!(device_type(&other).err(), Some(VirtioPciError::NotVirtio));
		let short = [0u8; 64];
		assert_eq!(is_virtio(&short).err(), Some(VirtioPciError::TooSmall));
		let virtio = base_config(VIRTIO_VENDOR, 0x1041);
		assert_eq!(is_virtio(&virtio).unwrap(), true);
		assert_eq!(device_type(&virtio).unwrap(), Some(1));
	}

	#[test]
	fn parses_common_notify_and_isr_caps() {
		let mut config = base_config(VIRTIO_VENDOR, 0x1044);
		put_cap(&mut config, 0x40, CAP_VENDOR, 0x60, VIRTIO_CFG_COMMON, 4, 0x1000, 0x400, 0);
		put_cap(&mut config, 0x60, CAP_VENDOR, 0x80, VIRTIO_CFG_NOTIFY, 4, 0x3000, 0x800, 4);
		put_cap(&mut config, 0x80, CAP_VENDOR, 0x00, VIRTIO_CFG_ISR, 4, 0x3800, 0x400, 0);
		let list = parse_capabilities(&config).unwrap();
		assert_eq!(list.len(), 3);
		let common = list.find(VIRTIO_CFG_COMMON).unwrap();
		assert_eq!(common.bar, 4);
		assert_eq!(common.offset, 0x1000);
		assert_eq!(common.length, 0x400);
		let notify = list.find(VIRTIO_CFG_NOTIFY).unwrap();
		assert_eq!(notify.notify_multiplier, 4);
		assert_eq!(notify.offset, 0x3000);
		assert_eq!(list.find(VIRTIO_CFG_ISR).unwrap().length, 0x400);
		assert_eq!(list.find(VIRTIO_CFG_DEVICE), None);
		assert_eq!(device_type(&config).unwrap(), Some(4));
	}

	#[test]
	fn skips_other_capabilities() {
		let mut config = base_config(VIRTIO_VENDOR, 0x1041);
		put_cap(&mut config, 0x40, 0x01, 0x60, 0, 0, 0, 0, 0);
		put_cap(&mut config, 0x60, CAP_VENDOR, 0x00, VIRTIO_CFG_COMMON, 1, 0x2000, 0x100, 0);
		let list = parse_capabilities(&config).unwrap();
		assert_eq!(list.len(), 1);
		assert_eq!(list.find(VIRTIO_CFG_COMMON).unwrap().bar, 1);
		assert_eq!(list.find(VIRTIO_CFG_NOTIFY), None);
	}

	#[test]
	fn refuses_bad_or_missing_capability_pointer() {
		let mut no_caps = base_config(VIRTIO_VENDOR, 0x1041);
		no_caps[0x06] = 0x00;
		assert_eq!(capability_pointer(&no_caps).unwrap(), 0);
		assert!(parse_capabilities(&no_caps).unwrap().is_empty());
		let mut unaligned = base_config(VIRTIO_VENDOR, 0x1041);
		unaligned[PCI_CAP_POINTER] = 0x41;
		assert_eq!(capability_pointer(&unaligned).err(), Some(VirtioPciError::BadCapabilityPointer));
		let mut low = base_config(VIRTIO_VENDOR, 0x1041);
		low[PCI_CAP_POINTER] = 0x04;
		assert_eq!(capability_pointer(&low).err(), Some(VirtioPciError::BadCapabilityPointer));
		let mut out = base_config(VIRTIO_VENDOR, 0x1041);
		out[PCI_CAP_POINTER] = 0xff;
		assert_eq!(capability_pointer(&out).err(), Some(VirtioPciError::BadCapabilityPointer));
	}

	#[test]
	fn refuses_loop_and_too_many_caps() {
		let mut looped = base_config(VIRTIO_VENDOR, 0x1041);
		put_cap(&mut looped, 0x40, CAP_VENDOR, 0x40, VIRTIO_CFG_COMMON, 4, 0x1000, 0x400, 0);
		assert_eq!(parse_capabilities(&looped).err(), Some(VirtioPciError::CapabilityLoop));
		let mut many = base_config(VIRTIO_VENDOR, 0x1041);
		for index in 0..(MAX_CAPS + 1) {
			let pointer = 0x40 + index * 20;
			let next = if index + 1 < MAX_CAPS + 1 { (pointer + 20) as u8 } else { 0 };
			put_cap(&mut many, pointer, CAP_VENDOR, next, VIRTIO_CFG_COMMON, 4, 0x1000, 0x400, 0);
		}
		assert_eq!(parse_capabilities(&many).err(), Some(VirtioPciError::TooManyCaps));
	}
}

//! J PCI configuration-space enumerator (docs/j-kernel.md parallel slice 3a).
//!
//! The device-discovery half of the HAL: a `PortIo` seam (the kernel plugs in
//! x86 `in`/`out`), the legacy 0xCF8/0xCFC config mechanism, a probe that
//! skips absent functions (vendor 0xFFFF), a multi-function scan and a BAR
//! decode for I/O, 32-bit MMIO and 64-bit MMIO with region-size probing. No
//! allocation, no dependencies; host tests drive a mock port-I/O space.
#![cfg_attr(not(test), no_std)]

pub const CONFIG_ADDRESS: u16 = 0x0cf8;
pub const CONFIG_DATA: u16 = 0x0cfc;

/// The I/O port seam; the kernel supplies x86 `in`/`out`, tests a mock.
pub trait PortIo {
	fn read_u32(&mut self, port: u16) -> u32;
	fn write_u32(&mut self, port: u16, value: u32);
}

/// Encode a PCI config address (enable bit 31, bus/device/function/offset).
pub fn config_address(bus: u8, device: u8, function: u8, offset: u8) -> u32 {
	(1u32 << 31)
		| ((bus as u32) << 16)
		| (((device as u32) & 0x1f) << 11)
		| (((function as u32) & 0x07) << 8)
		| ((offset as u32) & 0xfc)
}

/// Read one aligned 32-bit config register from a function.
pub fn config_read(io: &mut impl PortIo, bus: u8, device: u8, function: u8, offset: u8) -> u32 {
	io.write_u32(CONFIG_ADDRESS, config_address(bus, device, function, offset));
	io.read_u32(CONFIG_DATA)
}

fn config_write(io: &mut impl PortIo, bus: u8, device: u8, function: u8, offset: u8, value: u32) {
	io.write_u32(CONFIG_ADDRESS, config_address(bus, device, function, offset));
	io.write_u32(CONFIG_DATA, value);
}

/// One decoded base-address register.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Bar {
	Io { base: u32, size: u32 },
	Memory32 { base: u32, size: u32 },
	Memory64 { base: u64, size: u64 },
	Unimplemented,
}

/// A probed PCI function.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct Device {
	pub bus: u8,
	pub device: u8,
	pub function: u8,
	pub vendor_id: u16,
	pub device_id: u16,
	pub class_code: u8,
	pub subclass: u8,
	pub prog_if: u8,
	pub header_type: u8,
	pub bars: [Bar; 6],
}

impl Device {
	/// Standard endpoint header (type 0x00, ignoring the multi-function bit).
	pub fn is_endpoint(&self) -> bool {
		(self.header_type & 0x7f) == 0
	}

	/// Multi-function device flag (header type bit 7).
	pub fn is_multifunction(&self) -> bool {
		(self.header_type & 0x80) != 0
	}
}

/// Probe a BAR's size mask: write all ones, read the returned mask, restore.
fn probe_mask(io: &mut impl PortIo, bus: u8, device: u8, function: u8, offset: u8) -> u32 {
	let original = config_read(io, bus, device, function, offset);
	config_write(io, bus, device, function, offset, 0xffff_ffff);
	let mask = config_read(io, bus, device, function, offset);
	config_write(io, bus, device, function, offset, original);
	mask
}

fn decode_bars(io: &mut impl PortIo, bus: u8, device: u8, function: u8) -> [Bar; 6] {
	let mut bars = [Bar::Unimplemented; 6];
	let mut index = 0usize;
	while index < 6 {
		let offset = 0x10 + (index as u8) * 4;
		let raw = config_read(io, bus, device, function, offset);
		if raw == 0 {
			index += 1;
			continue;
		}
		if raw & 0x1 == 1 {
			// I/O space: bits 1..0 are the indicator, bits above are the base.
			let base = raw & !0x3;
			let mask = probe_mask(io, bus, device, function, offset);
			let size = (!(mask & !0x3)).wrapping_add(1);
			bars[index] = Bar::Io { base, size };
			index += 1;
			continue;
		}
		match (raw >> 1) & 0x3 {
			0 => {
				let base = raw & !0xf;
				let mask = probe_mask(io, bus, device, function, offset);
				let size = (!(mask & !0xf)).wrapping_add(1);
				bars[index] = Bar::Memory32 { base, size };
				index += 1;
			}
			2 if index + 1 < 6 => {
				let high_offset = 0x10 + ((index + 1) as u8) * 4;
				let high = config_read(io, bus, device, function, high_offset);
				let low_mask = probe_mask(io, bus, device, function, offset);
				let high_mask = probe_mask(io, bus, device, function, high_offset);
				let mask64 = ((high_mask as u64) << 32) | ((low_mask & !0xf) as u64);
				let size = (!mask64).wrapping_add(1);
				let base = ((high as u64) << 32) | ((raw & !0xf) as u64);
				bars[index] = Bar::Memory64 { base, size };
				bars[index + 1] = Bar::Unimplemented;
				index += 2;
			}
			_ => {
				bars[index] = Bar::Unimplemented;
				index += 1;
			}
		}
	}
	bars
}

/// Probe one PCI function. `None` when no device answers (vendor 0xFFFF).
pub fn probe(io: &mut impl PortIo, bus: u8, device: u8, function: u8) -> Option<Device> {
	let id = config_read(io, bus, device, function, 0x00);
	let vendor_id = (id & 0xffff) as u16;
	if vendor_id == 0xffff {
		return None;
	}
	let device_id = (id >> 16) as u16;
	let class = config_read(io, bus, device, function, 0x08);
	let header = config_read(io, bus, device, function, 0x0c);
	let header_type = ((header >> 16) & 0xff) as u8;
	let bars = if (header_type & 0x7f) == 0 {
		decode_bars(io, bus, device, function)
	} else {
		[Bar::Unimplemented; 6]
	};
	Some(Device {
		bus,
		device,
		function,
		vendor_id,
		device_id,
		class_code: (class >> 24) as u8,
		subclass: ((class >> 16) & 0xff) as u8,
		prog_if: ((class >> 8) & 0xff) as u8,
		header_type,
		bars,
	})
}

/// Visit every function on one bus, honouring the multi-function header bit.
pub fn for_each_bus(io: &mut impl PortIo, bus: u8, mut visit: impl FnMut(Device)) {
	for device in 0..32u8 {
		let function0 = probe(io, bus, device, 0);
		let multi = function0.map_or(false, |found| found.is_multifunction());
		if let Some(found) = function0 {
			visit(found);
		}
		if multi {
			for function in 1..8u8 {
				if let Some(found) = probe(io, bus, device, function) {
					visit(found);
				}
			}
		}
	}
}

/// Visit every PCI function on every bus.
pub fn for_each(io: &mut impl PortIo, mut visit: impl FnMut(Device)) {
	for bus in 0..=255u8 {
		for_each_bus(io, bus, &mut visit);
	}
}

#[cfg(test)]
mod tests {
	use super::*;

	struct MockFunction {
		bus: u8,
		device: u8,
		function: u8,
		config: [u32; 16],
		bar_masks: [u32; 6],
		bar_probe: [bool; 6],
	}

	impl MockFunction {
		fn new(bus: u8, device: u8, function: u8) -> Self {
			Self {
				bus,
				device,
				function,
				config: [0; 16],
				bar_masks: [0; 6],
				bar_probe: [false; 6],
			}
		}

		fn set_id(&mut self, vendor: u16, device_id: u16) {
			self.config[0] = (vendor as u32) | ((device_id as u32) << 16);
		}

		fn set_class(&mut self, class: u8, subclass: u8, prog_if: u8) {
			self.config[2] = ((class as u32) << 24) | ((subclass as u32) << 16) | ((prog_if as u32) << 8);
		}

		fn set_header_type(&mut self, header_type: u8) {
			self.config[3] = (self.config[3] & !0x00ff_0000) | ((header_type as u32) << 16);
		}

		fn set_bar(&mut self, index: usize, raw: u32, mask: u32) {
			self.config[4 + index] = raw;
			self.bar_masks[index] = mask;
		}
	}

	struct MockIo {
		address: u32,
		functions: Vec<MockFunction>,
	}

	impl MockIo {
		fn new(functions: Vec<MockFunction>) -> Self {
			Self { address: 0, functions }
		}

		fn find(&mut self, bus: u8, device: u8, function: u8) -> Option<&mut MockFunction> {
			self.functions
				.iter_mut()
				.find(|f| f.bus == bus && f.device == device && f.function == function)
		}
	}

	fn decode_address(address: u32) -> Option<(u8, u8, u8, usize)> {
		if address & 0x8000_0000 == 0 {
			return None;
		}
		let bus = ((address >> 16) & 0xff) as u8;
		let device = ((address >> 11) & 0x1f) as u8;
		let function = ((address >> 8) & 0x07) as u8;
		let register = ((address & 0xfc) / 4) as usize;
		Some((bus, device, function, register))
	}

	impl PortIo for MockIo {
		fn read_u32(&mut self, port: u16) -> u32 {
			if port == CONFIG_ADDRESS {
				return self.address;
			}
			if port != CONFIG_DATA {
				return 0xffff_ffff;
			}
			let (bus, device, function, register) = match decode_address(self.address) {
				Some(decoded) => decoded,
				None => return 0xffff_ffff,
			};
			let function = match self.find(bus, device, function) {
				Some(found) => found,
				None => return 0xffff_ffff,
			};
			if (4..10).contains(&register) {
				let index = register - 4;
				if function.bar_probe[index] {
					return function.bar_masks[index];
				}
			}
			*function.config.get(register).unwrap_or(&0xffff_ffff)
		}

		fn write_u32(&mut self, port: u16, value: u32) {
			if port == CONFIG_ADDRESS {
				self.address = value;
				return;
			}
			if port != CONFIG_DATA {
				return;
			}
			let (bus, device, function, register) = match decode_address(self.address) {
				Some(decoded) => decoded,
				None => return,
			};
			let function = match self.find(bus, device, function) {
				Some(found) => found,
				None => return,
			};
			if (4..10).contains(&register) {
				let index = register - 4;
				function.bar_probe[index] = value == 0xffff_ffff;
			}
			if register < function.config.len() {
				function.config[register] = value;
			}
		}
	}

	fn sample_io() -> MockIo {
		let mut function = MockFunction::new(0, 2, 0);
		function.set_id(0x8086, 0x1234);
		function.set_class(0x02, 0x80, 0x00);
		function.set_header_type(0x00);
		function.set_bar(0, 0xfebf_0000, 0xffff_f000);
		function.set_bar(1, 0x0000_c041, 0xffff_ffc1);
		function.set_bar(2, 0x0000_0004, 0xffff_0000);
		function.set_bar(3, 0x0000_0001, 0xffff_ffff);
		MockIo::new(vec![function])
	}

	#[test]
	fn config_address_encodes_and_masks_the_fields() {
		assert_eq!(config_address(0x3b, 0x1f, 0x7, 0xfc), 0x803b_fffc);
		assert_eq!(config_address(0, 2, 0, 0xff) & 0xff, 0xfc);
		assert_eq!(config_address(0, 2, 0, 0x00), 0x8000_1000);
	}

	#[test]
	fn probe_decodes_identity_and_class() {
		let mut io = sample_io();
		let device = probe(&mut io, 0, 2, 0).unwrap();
		assert_eq!(device.vendor_id, 0x8086);
		assert_eq!(device.device_id, 0x1234);
		assert_eq!(device.class_code, 0x02);
		assert_eq!(device.subclass, 0x80);
		assert_eq!(device.prog_if, 0x00);
		assert!(device.is_endpoint());
		assert!(!device.is_multifunction());
	}

	#[test]
	fn bar_decode_covers_io_mmio32_and_mmio64() {
		let mut io = sample_io();
		let device = probe(&mut io, 0, 2, 0).unwrap();
		assert_eq!(device.bars[0], Bar::Memory32 { base: 0xfebf_0000, size: 0x1000 });
		assert_eq!(device.bars[1], Bar::Io { base: 0xc040, size: 0x40 });
		assert_eq!(device.bars[2], Bar::Memory64 { base: 0x1_0000_0000, size: 0x1_0000 });
		assert_eq!(device.bars[3], Bar::Unimplemented);
		assert_eq!(device.bars[4], Bar::Unimplemented);
		assert_eq!(device.bars[5], Bar::Unimplemented);
	}

	#[test]
	fn absent_function_returns_none() {
		let mut io = sample_io();
		assert_eq!(probe(&mut io, 0, 3, 0), None);
		assert_eq!(probe(&mut io, 1, 2, 0), None);
	}

	#[test]
	fn multifunction_scan_visits_each_function() {
		let mut first = MockFunction::new(0, 4, 0);
		first.set_id(0x1af4, 0x1001);
		first.set_header_type(0x80);
		let mut second = MockFunction::new(0, 4, 1);
		second.set_id(0x1af4, 0x1002);
		second.set_header_type(0x00);
		let mut io = MockIo::new(vec![first, second]);
		let mut found = Vec::new();
		for_each_bus(&mut io, 0, |device| {
			found.push((device.device, device.function, device.device_id));
		});
		assert_eq!(found, vec![(4, 0, 0x1001), (4, 1, 0x1002)]);
	}

	#[test]
	fn single_function_device_skips_other_functions() {
		let mut first = MockFunction::new(0, 5, 0);
		first.set_id(0x1234, 0x5678);
		first.set_header_type(0x00);
		let mut stray = MockFunction::new(0, 5, 1);
		stray.set_id(0x1234, 0x9999);
		let mut io = MockIo::new(vec![first, stray]);
		let mut found = Vec::new();
		for_each_bus(&mut io, 0, |device| {
			found.push((device.device, device.function));
		});
		assert_eq!(found, vec![(5, 0)]);
	}

	#[test]
	fn bar_size_probe_restores_the_original_value() {
		let mut io = sample_io();
		let _ = probe(&mut io, 0, 2, 0).unwrap();
		let device = probe(&mut io, 0, 2, 0).unwrap();
		assert_eq!(device.bars[0], Bar::Memory32 { base: 0xfebf_0000, size: 0x1000 });
		assert_eq!(device.bars[1], Bar::Io { base: 0xc040, size: 0x40 });
		assert_eq!(device.bars[2], Bar::Memory64 { base: 0x1_0000_0000, size: 0x1_0000 });
	}

	#[test]
	fn bridge_header_has_no_bars() {
		let mut function = MockFunction::new(0, 6, 0);
		function.set_id(0x8086, 0x244e);
		function.set_class(0x06, 0x04, 0x00);
		function.set_header_type(0x01);
		let mut io = MockIo::new(vec![function]);
		let device = probe(&mut io, 0, 6, 0).unwrap();
		assert!(!device.is_endpoint());
		assert_eq!(device.bars, [Bar::Unimplemented; 6]);
	}
}

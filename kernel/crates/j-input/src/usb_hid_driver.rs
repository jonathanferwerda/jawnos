//! USB HID class driver over a [`UsbTransport`] seam (`docs/j-kernel.md`
//! Slice 8, job 00001459).
//!
//! The host-testable USB HID kernel driver: the 8-byte setup packet with the
//! standard and HID class request constructors, the device descriptor (18
//! bytes) and the configuration walk (interface 0x03 HID, HID descriptor 0x21
//! with its report length, interrupt-IN endpoint 0x03), a bounded HID
//! report-descriptor item parser (report size/count/id, usage page/usage and
//! the Input main item) yielding the input report layout, and [`HidDevice`],
//! which enumerates a device (`GET_DESCRIPTOR`, `SET_ADDRESS`,
//! `SET_CONFIGURATION`, boot protocol, idle) and polls interrupt-IN reports
//! decoded by [`crate::usb_hid`] into [`InputQueue`](crate::InputQueue)
//! events. No_std, allocation-free and no MMIO: the kernel supplies the real
//! transport over [`crate::usb_host`], and host tests use [`MockUsb`].

use crate::usb_hid::{HidEvents, HidKeyboard, HidMouse, HID_KEYBOARD_REPORT_LEN};
use crate::{InputCap, InputError, InputQueue};

// ---------------------------------------------------------------- requests

/// Standard request: GET_STATUS.
pub const USB_REQ_GET_STATUS: u8 = 0x00;
/// Standard request: SET_ADDRESS.
pub const USB_REQ_SET_ADDRESS: u8 = 0x05;
/// Standard request: GET_DESCRIPTOR.
pub const USB_REQ_GET_DESCRIPTOR: u8 = 0x06;
/// Standard request: SET_CONFIGURATION.
pub const USB_REQ_SET_CONFIGURATION: u8 = 0x09;
/// HID class request: SET_IDLE (0x0A, interface recipient).
pub const USB_REQ_SET_IDLE: u8 = 0x0A;
/// HID class request: SET_PROTOCOL (0x0B, interface recipient).
pub const USB_REQ_SET_PROTOCOL: u8 = 0x0B;

/// bmRequestType: device-to-host standard device request (0x80).
pub const RT_STANDARD_DEVICE_IN: u8 = 0x80;
/// bmRequestType: host-to-device standard device request (0x00).
pub const RT_STANDARD_DEVICE_OUT: u8 = 0x00;
/// bmRequestType: interface recipient, class request (0x21).
pub const RT_CLASS_INTERFACE_OUT: u8 = 0x21;

/// Descriptor type: device.
pub const DESC_DEVICE: u8 = 0x01;
/// Descriptor type: configuration.
pub const DESC_CONFIGURATION: u8 = 0x02;
/// Descriptor type: string.
pub const DESC_STRING: u8 = 0x03;
/// Descriptor type: interface.
pub const DESC_INTERFACE: u8 = 0x04;
/// Descriptor type: endpoint.
pub const DESC_ENDPOINT: u8 = 0x05;
/// Descriptor type: HID (class descriptor 0x21).
pub const DESC_HID: u8 = 0x21;
/// Descriptor type: HID report (0x22).
pub const DESC_HID_REPORT: u8 = 0x22;

/// Interface class: HID (0x03).
pub const CLASS_HID: u8 = 0x03;
/// HID subclass: boot interface (0x01).
pub const SUBCLASS_BOOT: u8 = 0x01;
/// HID protocol: boot keyboard (0x01).
pub const PROTOCOL_KEYBOARD: u8 = 0x01;
/// HID protocol: boot mouse (0x02).
pub const PROTOCOL_MOUSE: u8 = 0x02;
/// HID protocol: none (0x00).
pub const PROTOCOL_NONE: u8 = 0x00;

/// Endpoint transfer type mask and the interrupt value (0x03).
pub const EP_TRANSFER_MASK: u8 = 0x03;
/// Endpoint transfer type: interrupt.
pub const EP_TRANSFER_INTERRUPT: u8 = 0x03;
/// Endpoint address direction bit: IN.
pub const EP_DIR_IN: u8 = 0x80;

/// The address the driver assigns a device during enumeration.
pub const USB_DEVICE_ADDRESS: u8 = 1;
/// Most bytes one configuration descriptor may carry.
pub const MAX_CONFIG_BYTES: usize = 256;
/// Most interrupt-IN endpoints kept from one configuration.
pub const MAX_ENDPOINTS: usize = 4;
/// Most bytes one HID report descriptor may carry.
pub const HID_REPORT_DESCRIPTOR_MAX: usize = 256;
/// Most HID report-descriptor items the parser walks.
pub const HID_MAX_ITEMS: usize = 64;
/// Largest input report the driver decodes, in bytes.
pub const MAX_REPORT_BYTES: usize = 8;

/// A bounded USB error.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum UsbError {
	/// A control or interrupt transfer was stalled.
	Stall,
	/// No device answered.
	NoDevice,
	/// The descriptor is malformed, truncated or of the wrong type.
	BadDescriptor,
	/// No HID interface or interrupt-IN endpoint in the configuration.
	NoHidInterface,
	/// The report descriptor has an unsupported or oversized item.
	BadReportDescriptor,
	/// The interrupt-IN report is shorter than the protocol requires.
	ShortTransfer,
	/// The report is longer than a HID report may be.
	ReportTooLarge,
	/// The controller ring is full.
	QueueFull,
	/// A controller ring depth was not a power of two in bounds.
	BadRingDepth,
	/// A value does not fit its descriptor or context field.
	FieldOverflow,
	/// The device does not support the request.
	Unsupported,
	/// The input capability refused the event.
	CapabilityDenied,
}

impl UsbError {
	/// Stable short code for kernel log lines and tests.
	pub fn code(self) -> &'static str {
		match self {
			UsbError::Stall => "JUSB_STALL",
			UsbError::NoDevice => "JUSB_NO_DEVICE",
			UsbError::BadDescriptor => "JUSB_BAD_DESCRIPTOR",
			UsbError::NoHidInterface => "JUSB_NO_HID_INTERFACE",
			UsbError::BadReportDescriptor => "JUSB_BAD_REPORT_DESCRIPTOR",
			UsbError::ShortTransfer => "JUSB_SHORT_TRANSFER",
			UsbError::ReportTooLarge => "JUSB_REPORT_TOO_LARGE",
			UsbError::QueueFull => "JUSB_QUEUE_FULL",
			UsbError::BadRingDepth => "JUSB_BAD_RING_DEPTH",
			UsbError::FieldOverflow => "JUSB_FIELD_OVERFLOW",
			UsbError::Unsupported => "JUSB_UNSUPPORTED",
			UsbError::CapabilityDenied => "JUSB_CAPABILITY_DENIED",
		}
	}
}

impl From<InputError> for UsbError {
	fn from(error: InputError) -> UsbError {
		match error {
			InputError::CapabilityDenied => UsbError::CapabilityDenied,
			InputError::QueueFull => UsbError::QueueFull,
			_ => UsbError::Unsupported,
		}
	}
}

// ---------------------------------------------------------------- setup packet

/// One 8-byte USB setup packet.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct SetupPacket {
	/// Request type byte (direction, type and recipient).
	pub bm_request_type: u8,
	/// Request code.
	pub b_request: u8,
	/// Value field (descriptor type/index, address or protocol).
	pub w_value: u16,
	/// Index field (language id or interface number).
	pub w_index: u16,
	/// Number of bytes in the data stage.
	pub w_length: u16,
}

impl SetupPacket {
	/// Encode the packet as the 8 little-endian bytes the setup stage sends.
	pub fn to_bytes(&self) -> [u8; 8] {
		let mut out = [0u8; 8];
		out[0] = self.bm_request_type;
		out[1] = self.b_request;
		out[2..4].copy_from_slice(&self.w_value.to_le_bytes());
		out[4..6].copy_from_slice(&self.w_index.to_le_bytes());
		out[6..8].copy_from_slice(&self.w_length.to_le_bytes());
		out
	}

	/// Decode the 8 little-endian setup bytes.
	pub fn from_bytes(bytes: &[u8; 8]) -> SetupPacket {
		SetupPacket {
			bm_request_type: bytes[0],
			b_request: bytes[1],
			w_value: u16::from_le_bytes([bytes[2], bytes[3]]),
			w_index: u16::from_le_bytes([bytes[4], bytes[5]]),
			w_length: u16::from_le_bytes([bytes[6], bytes[7]]),
		}
	}

	/// True when the data stage flows device to host.
	pub fn is_device_to_host(&self) -> bool {
		self.bm_request_type & 0x80 != 0
	}

	/// Recipient code (0 device, 1 interface, 2 endpoint, 3 other).
	pub fn recipient(&self) -> u8 {
		self.bm_request_type & 0x1F
	}

	/// Request type code (0 standard, 1 class, 2 vendor).
	pub fn request_type(&self) -> u8 {
		(self.bm_request_type >> 5) & 0x03
	}

	/// `GET_DESCRIPTOR` for `desc_type` with an index and language id.
	pub fn get_descriptor(desc_type: u8, index: u8, lang: u16, length: u16) -> SetupPacket {
		SetupPacket {
			bm_request_type: RT_STANDARD_DEVICE_IN,
			b_request: USB_REQ_GET_DESCRIPTOR,
			w_value: ((desc_type as u16) << 8) | index as u16,
			w_index: lang,
			w_length: length,
		}
	}

	/// `GET_DESCRIPTOR` for the HID report descriptor of `interface`.
	pub fn hid_get_descriptor(interface: u8, desc_type: u8, length: u16) -> SetupPacket {
		SetupPacket {
			bm_request_type: 0x81,
			b_request: USB_REQ_GET_DESCRIPTOR,
			w_value: (desc_type as u16) << 8,
			w_index: interface as u16,
			w_length: length,
		}
	}

	/// `SET_ADDRESS` for `address` (7 bits).
	pub fn set_address(address: u8) -> SetupPacket {
		SetupPacket {
			bm_request_type: RT_STANDARD_DEVICE_OUT,
			b_request: USB_REQ_SET_ADDRESS,
			w_value: (address & 0x7F) as u16,
			w_index: 0,
			w_length: 0,
		}
	}

	/// `SET_CONFIGURATION` to `value`.
	pub fn set_configuration(value: u8) -> SetupPacket {
		SetupPacket {
			bm_request_type: RT_STANDARD_DEVICE_OUT,
			b_request: USB_REQ_SET_CONFIGURATION,
			w_value: value as u16,
			w_index: 0,
			w_length: 0,
		}
	}

	/// HID class `SET_IDLE` (duration in 4 ms units, 0 = indefinite).
	pub fn hid_set_idle(interface: u8, duration: u8) -> SetupPacket {
		SetupPacket {
			bm_request_type: RT_CLASS_INTERFACE_OUT,
			b_request: USB_REQ_SET_IDLE,
			w_value: (duration as u16) << 8,
			w_index: interface as u16,
			w_length: 0,
		}
	}

	/// HID class `SET_PROTOCOL` (0 none, 1 boot).
	pub fn hid_set_protocol(interface: u8, protocol: u8) -> SetupPacket {
		SetupPacket {
			bm_request_type: RT_CLASS_INTERFACE_OUT,
			b_request: USB_REQ_SET_PROTOCOL,
			w_value: protocol as u16,
			w_index: interface as u16,
			w_length: 0,
		}
	}
}

// ---------------------------------------------------------------- descriptors

/// One 18-byte device descriptor.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct DeviceDescriptor {
	/// USB specification release (bcdUSB, 0x0200 for USB 2.0).
	pub bcd_usb: u16,
	/// Device class (0 when the class lives on the interface).
	pub device_class: u8,
	/// Device subclass.
	pub device_subclass: u8,
	/// Device protocol.
	pub device_protocol: u8,
	/// Maximum packet size of endpoint 0.
	pub max_packet_size0: u8,
	/// Vendor id.
	pub vendor_id: u16,
	/// Product id.
	pub product_id: u16,
	/// Device release (bcdDevice).
	pub bcd_device: u16,
	/// Manufacturer string index.
	pub manufacturer: u8,
	/// Product string index.
	pub product: u8,
	/// Serial-number string index.
	pub serial_number: u8,
	/// Number of configurations.
	pub num_configurations: u8,
}

impl DeviceDescriptor {
	/// Wire length of a device descriptor.
	pub const LEN: usize = 18;

	/// Parse 18 bytes, refusing a wrong type or a short descriptor.
	pub fn parse(bytes: &[u8]) -> Result<DeviceDescriptor, UsbError> {
		if bytes.len() < Self::LEN || bytes[0] < Self::LEN as u8 || bytes[1] != DESC_DEVICE {
			return Err(UsbError::BadDescriptor);
		}
		Ok(DeviceDescriptor {
			bcd_usb: u16::from_le_bytes([bytes[2], bytes[3]]),
			device_class: bytes[4],
			device_subclass: bytes[5],
			device_protocol: bytes[6],
			max_packet_size0: bytes[7],
			vendor_id: u16::from_le_bytes([bytes[8], bytes[9]]),
			product_id: u16::from_le_bytes([bytes[10], bytes[11]]),
			bcd_device: u16::from_le_bytes([bytes[12], bytes[13]]),
			manufacturer: bytes[14],
			product: bytes[15],
			serial_number: bytes[16],
			num_configurations: bytes[17],
		})
	}

	/// Encode the descriptor into its 18 wire bytes.
	pub fn to_bytes(&self) -> [u8; DeviceDescriptor::LEN] {
		let mut out = [0u8; DeviceDescriptor::LEN];
		out[0] = DeviceDescriptor::LEN as u8;
		out[1] = DESC_DEVICE;
		out[2..4].copy_from_slice(&self.bcd_usb.to_le_bytes());
		out[4] = self.device_class;
		out[5] = self.device_subclass;
		out[6] = self.device_protocol;
		out[7] = self.max_packet_size0;
		out[8..10].copy_from_slice(&self.vendor_id.to_le_bytes());
		out[10..12].copy_from_slice(&self.product_id.to_le_bytes());
		out[12..14].copy_from_slice(&self.bcd_device.to_le_bytes());
		out[14] = self.manufacturer;
		out[15] = self.product;
		out[16] = self.serial_number;
		out[17] = self.num_configurations;
		out
	}
}

/// The HID class descriptor (type 0x21) of an interface.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct HidInfo {
	/// Interface number the descriptor belongs to.
	pub interface: u8,
	/// HID specification release (bcdHID).
	pub bcd_hid: u16,
	/// Country code.
	pub country: u8,
	/// `wDescriptorLength` of the report descriptor.
	pub report_length: u16,
	/// Interface protocol (1 boot keyboard, 2 boot mouse, 0 none).
	pub protocol: u8,
}

/// One interrupt-IN endpoint descriptor of a configuration.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct EndpointInfo {
	/// Endpoint address (bit 7 set for IN).
	pub address: u8,
	/// Transfer type bits (0x03 interrupt).
	pub attributes: u8,
	/// Maximum packet size.
	pub max_packet: u16,
	/// Polling interval.
	pub interval: u8,
}

/// The parsed result of a configuration descriptor walk.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct ConfigurationInfo {
	/// Configuration value to select with `SET_CONFIGURATION`.
	pub config_value: u8,
	/// Total length the configuration claims.
	pub total_length: u16,
	/// Interfaces the configuration declares.
	pub num_interfaces: u8,
	/// The HID interface, when the configuration carries one.
	pub hid: Option<HidInfo>,
	/// Interrupt-IN endpoints found in the configuration.
	pub endpoints: [EndpointInfo; MAX_ENDPOINTS],
	/// Endpoints filled in `endpoints`.
	pub endpoint_count: u8,
}

/// Walk a configuration descriptor: the configuration, interface, HID class
/// and endpoint descriptors in one buffer, every length checked.
pub fn parse_configuration(bytes: &[u8]) -> Result<ConfigurationInfo, UsbError> {
	if bytes.len() < 9 || bytes[0] < 9 || bytes[1] != DESC_CONFIGURATION {
		return Err(UsbError::BadDescriptor);
	}
	let total_length = u16::from_le_bytes([bytes[2], bytes[3]]);
	if total_length as usize > bytes.len() {
		return Err(UsbError::BadDescriptor);
	}
	let mut out = ConfigurationInfo {
		config_value: bytes[5],
		total_length,
		num_interfaces: bytes[4],
		hid: None,
		endpoints: [EndpointInfo {
			address: 0,
			attributes: 0,
			max_packet: 0,
			interval: 0,
		}; MAX_ENDPOINTS],
		endpoint_count: 0,
	};
	let mut current_interface: u8 = 0;
	let mut current_protocol: u8 = 0;
	let mut hid_interface = false;
	let limit = total_length as usize;
	let mut at = 9usize;
	while at + 2 <= limit {
		let length = bytes[at] as usize;
		let kind = bytes[at + 1];
		if length < 2 || at + length > limit {
			return Err(UsbError::BadDescriptor);
		}
		let body = &bytes[at..at + length];
		match kind {
			DESC_INTERFACE if length >= 9 => {
				current_interface = body[2];
				current_protocol = body[7];
				hid_interface = body[5] == CLASS_HID;
			}
			DESC_HID if length >= 9 && hid_interface && out.hid.is_none() => {
				let mut report_length = 0u16;
				let descriptors = if body[5] < 8 { body[5] } else { 8 };
				for n in 0..descriptors as usize {
					let entry = 6 + n * 3;
					if entry + 3 <= length && body[entry] == DESC_HID_REPORT {
						report_length = u16::from_le_bytes([body[entry + 1], body[entry + 2]]);
						break;
					}
				}
				out.hid = Some(HidInfo {
					interface: current_interface,
					bcd_hid: u16::from_le_bytes([body[2], body[3]]),
					country: body[4],
					report_length,
					protocol: current_protocol,
				});
			}
			DESC_ENDPOINT if length >= 7 => {
				let address = body[2];
				let attributes = body[3] & EP_TRANSFER_MASK;
				if address & EP_DIR_IN != 0
					&& attributes == EP_TRANSFER_INTERRUPT
					&& (out.endpoint_count as usize) < MAX_ENDPOINTS
				{
					out.endpoints[out.endpoint_count as usize] = EndpointInfo {
						address,
						attributes,
						max_packet: u16::from_le_bytes([body[4], body[5]]),
						interval: body[6],
					};
					out.endpoint_count += 1;
				}
			}
			_ => {}
		}
		at += length;
	}
	if at != limit {
		return Err(UsbError::BadDescriptor);
	}
	Ok(out)
}

// ---------------------------------------------------------------- report descriptor

/// The input report layout a HID report descriptor declares.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct HidLayout {
	/// Usage page of the application collection (0x01 Generic Desktop).
	pub usage_page: u16,
	/// Usage of the application collection (0x06 Keyboard, 0x02 Mouse).
	pub usage: u16,
	/// Report id of the input report (0 when the descriptor uses none).
	pub report_id: u8,
	/// Total input bits the Input main items declare.
	pub report_bits: u16,
	/// Input report length in bytes (`report_bits` rounded up).
	pub report_bytes: u16,
	/// True for a Generic Desktop Keyboard application collection.
	pub boot_keyboard: bool,
	/// True for a Generic Desktop Mouse application collection.
	pub boot_mouse: bool,
}

/// One decoded HID report-descriptor short item.
struct ReportItem {
	/// Item type: 0 main, 1 global, 2 local, 3 a skipped long item.
	kind: u8,
	/// Item tag (Usage Page 0x0, Usage 0x0, Input 0x8, Report Size 0x7, ...).
	tag: u8,
	/// Item data, little-endian, 0 for a zero-size item.
	value: u32,
}

/// Walk one short item of a HID report descriptor. A long item (0xFE) is
/// skipped by its declared data length; a truncated item is refused.
fn next_report_item(bytes: &[u8], at: &mut usize) -> Result<Option<ReportItem>, UsbError> {
	if *at >= bytes.len() {
		return Ok(None);
	}
	let prefix = bytes[*at];
	if prefix == 0xFE {
		if *at + 3 > bytes.len() {
			return Err(UsbError::BadReportDescriptor);
		}
		let size = bytes[*at + 1] as usize;
		let tag = bytes[*at + 2] & 0x0F;
		*at += 3 + size;
		if *at > bytes.len() {
			return Err(UsbError::BadReportDescriptor);
		}
		return Ok(Some(ReportItem {
			kind: 3,
			tag,
			value: 0,
		}));
	}
	let size = match prefix & 0x03 {
		0 => 0usize,
		1 => 1,
		2 => 2,
		_ => 4,
	};
	if *at + 1 + size > bytes.len() {
		return Err(UsbError::BadReportDescriptor);
	}
	let mut value = 0u32;
	for k in 0..size {
		value |= (bytes[*at + 1 + k] as u32) << (8 * k);
	}
	*at += 1 + size;
	Ok(Some(ReportItem {
		kind: (prefix >> 2) & 0x03,
		tag: (prefix >> 4) & 0x0F,
		value,
	}))
}

/// Parse a HID report descriptor into the input report [`HidLayout`].
///
/// Global items (Usage Page 0x0, Report Size 0x7, Report ID 0x8, Report Count
/// 0x9) and local Usage items are tracked; each Input main item (tag 0x8)
/// adds `report size * report count` bits to the input report. The first
/// Usage of the descriptor's application collection classifies it as a boot
/// keyboard (Generic Desktop 0x06) or boot mouse (Generic Desktop 0x02).
/// A descriptor with no Input item, a zero-size item or more than
/// `MAX_REPORT_BYTES` of input is refused.
pub fn parse_report_descriptor(bytes: &[u8]) -> Result<HidLayout, UsbError> {
	let mut at = 0usize;
	let mut items = 0usize;
	let mut usage_page = 0u32;
	let mut report_size = 0u32;
	let mut report_count = 0u32;
	let mut report_id = 0u8;
	let mut usage: Option<u32> = None;
	let mut first_usage: Option<u32> = None;
	let mut first_page = 0u32;
	let mut input_bits = 0u32;
	let mut saw_input = false;
	while let Some(item) = next_report_item(bytes, &mut at)? {
		items += 1;
		if items > HID_MAX_ITEMS {
			return Err(UsbError::BadReportDescriptor);
		}
		match item.kind {
			1 => match item.tag {
				0x0 => {
					usage_page = item.value & 0xFFFF;
					usage = None;
				}
				0x7 => report_size = item.value,
				0x8 => {
					if item.value > 255 {
						return Err(UsbError::BadReportDescriptor);
					}
					report_id = item.value as u8;
				}
				0x9 => report_count = item.value,
				_ => {}
			},
			2 => {
				if item.tag == 0x0 && usage.is_none() {
					if item.value >> 16 != 0 {
						return Err(UsbError::BadReportDescriptor);
					}
					usage = Some(item.value);
					if first_usage.is_none() {
						first_page = usage_page;
						first_usage = Some(item.value);
					}
				}
			}
			0 => {
				if item.tag == 0x8 {
					if report_size == 0 || report_count == 0 {
						return Err(UsbError::BadReportDescriptor);
					}
					let bits = report_size
						.checked_mul(report_count)
						.ok_or(UsbError::ReportTooLarge)?;
					input_bits = input_bits
						.checked_add(bits)
						.ok_or(UsbError::ReportTooLarge)?;
					if input_bits > (MAX_REPORT_BYTES as u32) * 8 {
						return Err(UsbError::ReportTooLarge);
					}
					saw_input = true;
				}
				usage = None;
			}
			_ => {}
		}
	}
	let usage_value = match first_usage {
		Some(value) if saw_input => value,
		_ => return Err(UsbError::BadReportDescriptor),
	};
	Ok(HidLayout {
		usage_page: first_page as u16,
		usage: usage_value as u16,
		report_id,
		report_bits: input_bits as u16,
		report_bytes: ((input_bits + 7) / 8) as u16,
		boot_keyboard: first_page == 0x0001 && usage_value == 0x0006,
		boot_mouse: first_page == 0x0001 && usage_value == 0x0002,
	})
}

// ---------------------------------------------------------------- transport seam

/// The transport a USB host driver plugs in behind: one control transfer
/// (endpoint 0) and one interrupt-IN poll. The kernel's HAL implements it
/// over [`crate::usb_host`] (xHCI/OHCI rings and MMIO); host tests use
/// [`MockUsb`].
pub trait UsbTransport {
	/// Run one control transfer: send `setup` and receive up to `data.len()`
	/// bytes for a device-to-host request (returns the byte count); a
	/// host-to-device request sends no data stage and returns 0.
	fn control(&mut self, setup: &SetupPacket, data: &mut [u8]) -> Result<usize, UsbError>;

	/// Poll one interrupt-IN report on `endpoint` into `buf`; `Ok(0)` when no
	/// report is pending, `Err(UsbError::Stall)` on a halted endpoint.
	fn interrupt_in(&mut self, endpoint: u8, buf: &mut [u8]) -> Result<usize, UsbError>;
}

/// A USB HID device driven over a [`UsbTransport`].
pub struct HidDevice<T: UsbTransport> {
	transport: T,
	device: DeviceDescriptor,
	config: ConfigurationInfo,
	layout: HidLayout,
	interface: u8,
	in_endpoint: u8,
	max_packet: u16,
	keyboard: HidKeyboard,
	mouse: HidMouse,
	reports: u32,
}

impl<T: UsbTransport> HidDevice<T> {
	/// Enumerate a HID device on `transport`: read the device descriptor,
	/// address it, read and walk its configuration, select it, fetch and
	/// parse the report descriptor and switch the interface to boot protocol
	/// with idle reporting.
	pub fn enumerate(mut transport: T) -> Result<HidDevice<T>, UsbError> {
		let mut device_bytes = [0u8; DeviceDescriptor::LEN];
		let setup = SetupPacket::get_descriptor(DESC_DEVICE, 0, 0, DeviceDescriptor::LEN as u16);
		let got = transport.control(&setup, &mut device_bytes)?;
		if got < DeviceDescriptor::LEN {
			return Err(UsbError::BadDescriptor);
		}
		let device = DeviceDescriptor::parse(&device_bytes)?;
		if device.num_configurations == 0 {
			return Err(UsbError::BadDescriptor);
		}
		transport.control(&SetupPacket::set_address(USB_DEVICE_ADDRESS), &mut [])?;

		let mut header = [0u8; 9];
		let setup = SetupPacket::get_descriptor(DESC_CONFIGURATION, 0, 0, 9);
		let got = transport.control(&setup, &mut header)?;
		if got < 9 || header[0] < 9 || header[1] != DESC_CONFIGURATION {
			return Err(UsbError::BadDescriptor);
		}
		let total = u16::from_le_bytes([header[2], header[3]]) as usize;
		if total < 9 || total > MAX_CONFIG_BYTES {
			return Err(UsbError::BadDescriptor);
		}
		let mut config_bytes = [0u8; MAX_CONFIG_BYTES];
		config_bytes[..9].copy_from_slice(&header);
		let mut rest = [0u8; MAX_CONFIG_BYTES];
		let setup = SetupPacket::get_descriptor(DESC_CONFIGURATION, 0, 0, total as u16);
		let got = transport.control(&setup, &mut rest[..total])?;
		if got < total {
			return Err(UsbError::BadDescriptor);
		}
		config_bytes[..total].copy_from_slice(&rest[..total]);
		let config = parse_configuration(&config_bytes[..total])?;
		let hid = config.hid.ok_or(UsbError::NoHidInterface)?;
		if config.endpoint_count == 0 {
			return Err(UsbError::NoHidInterface);
		}
		let endpoint = config.endpoints[0];
		if hid.report_length == 0 || hid.report_length as usize > HID_REPORT_DESCRIPTOR_MAX {
			return Err(UsbError::BadReportDescriptor);
		}
		transport.control(&SetupPacket::set_configuration(config.config_value), &mut [])?;

		let mut report_bytes = [0u8; HID_REPORT_DESCRIPTOR_MAX];
		let want = hid.report_length as usize;
		let setup =
			SetupPacket::hid_get_descriptor(hid.interface, DESC_HID_REPORT, hid.report_length);
		let got = transport.control(&setup, &mut report_bytes[..want])?;
		if got < want {
			return Err(UsbError::BadDescriptor);
		}
		let layout = parse_report_descriptor(&report_bytes[..got])?;
		let boot_protocol = if hid.protocol == PROTOCOL_MOUSE {
			PROTOCOL_MOUSE
		}
		else {
			PROTOCOL_KEYBOARD
		};
		transport.control(
			&SetupPacket::hid_set_protocol(hid.interface, boot_protocol),
			&mut [],
		)?;
		transport.control(&SetupPacket::hid_set_idle(hid.interface, 0), &mut [])?;

		Ok(HidDevice {
			transport,
			device,
			config,
			layout,
			interface: hid.interface,
			in_endpoint: endpoint.address,
			max_packet: endpoint.max_packet,
			keyboard: HidKeyboard::new(),
			mouse: HidMouse::new(),
			reports: 0,
		})
	}

	/// The device descriptor read during enumeration.
	pub fn device(&self) -> &DeviceDescriptor {
		&self.device
	}

	/// The configuration walk read during enumeration.
	pub fn config(&self) -> &ConfigurationInfo {
		&self.config
	}

	/// The report layout parsed from the report descriptor.
	pub fn layout(&self) -> &HidLayout {
		&self.layout
	}

	/// Interface number the HID interface uses.
	pub fn interface(&self) -> u8 {
		self.interface
	}

	/// Interrupt-IN endpoint address (bit 7 set).
	pub fn in_endpoint(&self) -> u8 {
		self.in_endpoint
	}

	/// Maximum packet size of the interrupt-IN endpoint.
	pub fn max_packet(&self) -> u16 {
		self.max_packet
	}

	/// Reports decoded so far.
	pub fn reports(&self) -> u32 {
		self.reports
	}

	/// Borrow the transport (host tests inspect the mock).
	pub fn transport(&self) -> &T {
		&self.transport
	}

	/// True when the device is a boot mouse layout.
	pub fn is_mouse(&self) -> bool {
		self.layout.boot_mouse
	}

	/// Poll one interrupt-IN report and inject its decoded events into
	/// `queue` with `cap`. Returns the number of events injected (0 when no
	/// report is pending).
	pub fn poll(&mut self, queue: &mut InputQueue, cap: InputCap) -> Result<usize, UsbError> {
		let mut buf = [0u8; MAX_REPORT_BYTES];
		let len = self.transport.interrupt_in(self.in_endpoint, &mut buf)?;
		if len == 0 {
			return Ok(0);
		}
		let events: HidEvents = if self.layout.boot_mouse {
			if len < crate::usb_hid::HID_MOUSE_REPORT_LEN {
				return Err(UsbError::ShortTransfer);
			}
			if len >= crate::usb_hid::HID_MOUSE_WHEEL_REPORT_LEN {
				self.mouse.wheel_report(&[buf[0], buf[1], buf[2], buf[3]])
			}
			else {
				self.mouse.report(&[buf[0], buf[1], buf[2]])
			}
		}
		else {
			if len < HID_KEYBOARD_REPORT_LEN {
				return Err(UsbError::ShortTransfer);
			}
			let mut report = [0u8; HID_KEYBOARD_REPORT_LEN];
			report.copy_from_slice(&buf[..HID_KEYBOARD_REPORT_LEN]);
			self.keyboard.report(&report)
		};
		self.reports = self.reports.saturating_add(1);
		let mut injected = 0usize;
		for event in events.as_slice() {
			queue.inject(cap, *event)?;
			injected += 1;
		}
		Ok(injected)
	}
}

// ---------------------------------------------------------------- mock device

/// Reports a [`MockUsb`] may queue for interrupt-IN polling.
pub const MAX_MOCK_REPORTS: usize = 8;

const KEYBOARD_REPORT_DESCRIPTOR: [u8; 45] = [
	0x05, 0x01, // Usage Page (Generic Desktop)
	0x09, 0x06, // Usage (Keyboard)
	0xA1, 0x01, // Collection (Application)
	0x05, 0x07, //   Usage Page (Key Codes)
	0x19, 0xE0, //   Usage Minimum (224)
	0x29, 0xE7, //   Usage Maximum (231)
	0x15, 0x00, //   Logical Minimum (0)
	0x25, 0x01, //   Logical Maximum (1)
	0x75, 0x01, //   Report Size (1)
	0x95, 0x08, //   Report Count (8)
	0x81, 0x02, //   Input (Data, Variable, Absolute)
	0x75, 0x08, //   Report Size (8)
	0x95, 0x01, //   Report Count (1)
	0x81, 0x01, //   Input (Constant)
	0x05, 0x07, //   Usage Page (Key Codes)
	0x19, 0x00, //   Usage Minimum (0)
	0x29, 0x65, //   Usage Maximum (101)
	0x15, 0x00, //   Logical Minimum (0)
	0x25, 0x65, //   Logical Maximum (101)
	0x75, 0x08, //   Report Size (8)
	0x95, 0x06, //   Report Count (6)
	0x81, 0x00, //   Input (Data, Array)
	0xC0, // End Collection
];

const MOUSE_REPORT_DESCRIPTOR: [u8; 50] = [
	0x05, 0x01, // Usage Page (Generic Desktop)
	0x09, 0x02, // Usage (Mouse)
	0xA1, 0x01, // Collection (Application)
	0x09, 0x01, //   Usage (Pointer)
	0xA1, 0x00, //   Collection (Physical)
	0x05, 0x09, //     Usage Page (Button)
	0x19, 0x01, //     Usage Minimum (1)
	0x29, 0x03, //     Usage Maximum (3)
	0x15, 0x00, //     Logical Minimum (0)
	0x25, 0x01, //     Logical Maximum (1)
	0x95, 0x03, //     Report Count (3)
	0x75, 0x01, //     Report Size (1)
	0x81, 0x02, //     Input (Data, Variable, Absolute)
	0x95, 0x01, //     Report Count (1)
	0x75, 0x05, //     Report Size (5)
	0x81, 0x01, //     Input (Constant)
	0x05, 0x01, //     Usage Page (Generic Desktop)
	0x09, 0x30, //     Usage (X)
	0x09, 0x31, //     Usage (Y)
	0x15, 0x81, //     Logical Minimum (-127)
	0x25, 0x7F, //     Logical Maximum (127)
	0x75, 0x08, //     Report Size (8)
	0x95, 0x02, //     Report Count (2)
	0x81, 0x06, //     Input (Data, Variable, Relative)
	0xC0, //   End Collection
	0xC0, // End Collection
];

/// A RAM-backed boot-protocol HID device for host tests: a keyboard or a
/// mouse descriptor set, scripted interrupt-IN reports and the requests the
/// driver sent.
#[derive(Clone, Copy, Debug)]
pub struct MockUsb {
	device: [u8; DeviceDescriptor::LEN],
	config: [u8; MAX_CONFIG_BYTES],
	config_len: usize,
	report: [u8; HID_REPORT_DESCRIPTOR_MAX],
	report_len: usize,
	queue: [[u8; MAX_REPORT_BYTES]; MAX_MOCK_REPORTS],
	queue_len: [u8; MAX_MOCK_REPORTS],
	queue_head: usize,
	queue_count: usize,
	controls: u32,
	last_setup: Option<SetupPacket>,
	address: u8,
	configuration: u8,
	protocol: u8,
	idle: u8,
	stall: bool,
}

impl MockUsb {
	/// A boot keyboard with the standard 45-byte report descriptor.
	pub fn keyboard() -> MockUsb {
		Self::build(true)
	}

	/// A boot mouse with the standard 52-byte report descriptor.
	pub fn mouse() -> MockUsb {
		Self::build(false)
	}

	fn build(is_keyboard: bool) -> MockUsb {
		let descriptor: &[u8] = if is_keyboard {
			&KEYBOARD_REPORT_DESCRIPTOR
		}
		else {
			&MOUSE_REPORT_DESCRIPTOR
		};
		let mut device = [0u8; DeviceDescriptor::LEN];
		device.copy_from_slice(&[
			18, DESC_DEVICE, 0x00, 0x02, 0x00, 0x00, 0x00, 8, 0x09, 0x12, 0x01, 0x00, 0x00, 0x01,
			1, 2, 3, 1,
		]);
		let protocol = if is_keyboard {
			PROTOCOL_KEYBOARD
		}
		else {
			PROTOCOL_MOUSE
		};
		let total: u16 = 9 + 9 + 9 + 7;
		let mut config = [0u8; MAX_CONFIG_BYTES];
		let mut at = 0usize;
		config[0..9]
			.copy_from_slice(&[9, DESC_CONFIGURATION, 0x22, 0x00, 1, 1, 0, 0x80, 50]);
		at += 9;
		config[at..at + 9].copy_from_slice(&[
			9,
			DESC_INTERFACE,
			0,
			0,
			1,
			CLASS_HID,
			SUBCLASS_BOOT,
			protocol,
			0,
		]);
		at += 9;
		config[at..at + 9].copy_from_slice(&[
			9,
			DESC_HID,
			0x11,
			0x01,
			0,
			1,
			DESC_HID_REPORT,
			(descriptor.len() & 0xFF) as u8,
			(descriptor.len() >> 8) as u8,
		]);
		at += 9;
		config[at..at + 7].copy_from_slice(&[7, DESC_ENDPOINT, 0x81, 0x03, 8, 0, 10]);
		at += 7;
		config[0..4].copy_from_slice(&[
			9,
			DESC_CONFIGURATION,
			(total & 0xFF) as u8,
			(total >> 8) as u8,
		]);
		let mut report = [0u8; HID_REPORT_DESCRIPTOR_MAX];
		report[..descriptor.len()].copy_from_slice(descriptor);
		MockUsb {
			device,
			config,
			config_len: at,
			report,
			report_len: descriptor.len(),
			queue: [[0u8; MAX_REPORT_BYTES]; MAX_MOCK_REPORTS],
			queue_len: [0u8; MAX_MOCK_REPORTS],
			queue_head: 0,
			queue_count: 0,
			controls: 0,
			last_setup: None,
			address: 0,
			configuration: 0,
			protocol: 0,
			idle: 0,
			stall: false,
		}
	}

	/// Queue one interrupt-IN report for the next poll.
	pub fn push_report(&mut self, report: &[u8]) -> Result<(), UsbError> {
		if report.len() > MAX_REPORT_BYTES {
			return Err(UsbError::ReportTooLarge);
		}
		if self.queue_count >= MAX_MOCK_REPORTS {
			return Err(UsbError::QueueFull);
		}
		let slot = (self.queue_head + self.queue_count) % MAX_MOCK_REPORTS;
		for (i, byte) in report.iter().enumerate() {
			self.queue[slot][i] = *byte;
		}
		self.queue_len[slot] = report.len() as u8;
		self.queue_count += 1;
		Ok(())
	}

	/// Make every control transfer stall (a failed transfer).
	pub fn set_stall(&mut self, stall: bool) {
		self.stall = stall;
	}

	/// Control transfers seen, including enumeration.
	pub fn controls(&self) -> u32 {
		self.controls
	}

	/// The last control setup packet, when one was sent.
	pub fn last_setup(&self) -> Option<SetupPacket> {
		self.last_setup
	}

	/// The address `SET_ADDRESS` selected.
	pub fn address(&self) -> u8 {
		self.address
	}

	/// The configuration `SET_CONFIGURATION` selected.
	pub fn configuration(&self) -> u8 {
		self.configuration
	}

	/// The boot protocol `SET_PROTOCOL` selected.
	pub fn protocol(&self) -> u8 {
		self.protocol
	}

	/// The idle duration `SET_IDLE` set.
	pub fn idle(&self) -> u8 {
		self.idle
	}

	/// Reports still queued for polling.
	pub fn pending(&self) -> usize {
		self.queue_count
	}
}

impl UsbTransport for MockUsb {
	fn control(&mut self, setup: &SetupPacket, data: &mut [u8]) -> Result<usize, UsbError> {
		self.controls = self.controls.saturating_add(1);
		self.last_setup = Some(*setup);
		if self.stall {
			return Err(UsbError::Stall);
		}
		if !setup.is_device_to_host() {
			match setup.b_request {
				USB_REQ_SET_ADDRESS => self.address = (setup.w_value & 0x7F) as u8,
				USB_REQ_SET_CONFIGURATION => self.configuration = (setup.w_value & 0xFF) as u8,
				USB_REQ_SET_PROTOCOL => self.protocol = (setup.w_value & 0xFF) as u8,
				USB_REQ_SET_IDLE => self.idle = ((setup.w_value >> 8) & 0xFF) as u8,
				_ => return Err(UsbError::Unsupported),
			}
			return Ok(0);
		}
		if setup.b_request != USB_REQ_GET_DESCRIPTOR {
			return Err(UsbError::Unsupported);
		}
		let desc_type = (setup.w_value >> 8) as u8;
		let source: &[u8] = match desc_type {
			DESC_DEVICE => &self.device,
			DESC_CONFIGURATION => &self.config[..self.config_len],
			DESC_HID_REPORT => &self.report[..self.report_len],
			_ => return Err(UsbError::Unsupported),
		};
		let mut n = setup.w_length as usize;
		if n > source.len() {
			n = source.len();
		}
		if n > data.len() {
			n = data.len();
		}
		data[..n].copy_from_slice(&source[..n]);
		Ok(n)
	}

	fn interrupt_in(&mut self, endpoint: u8, buf: &mut [u8]) -> Result<usize, UsbError> {
		if endpoint != 0x81 {
			return Err(UsbError::Stall);
		}
		if self.queue_count == 0 {
			return Ok(0);
		}
		let len = self.queue_len[self.queue_head] as usize;
		let mut n = len;
		if n > buf.len() {
			n = buf.len();
		}
		buf[..n].copy_from_slice(&self.queue[self.queue_head][..n]);
		self.queue_head = (self.queue_head + 1) % MAX_MOCK_REPORTS;
		self.queue_count -= 1;
		Ok(n)
	}
}

#[cfg(test)]
mod tests {
	use super::*;
	use crate::InputEvent;

	fn queue_with_owner() -> (InputQueue, InputCap) {
		let mut queue = InputQueue::new();
		let owner = queue.open_owner(0x5A).expect("owner cap");
		(queue, owner)
	}

	#[test]
	fn setup_packets_encode_and_decode() {
		let setup = SetupPacket::get_descriptor(DESC_DEVICE, 0, 0, 18);
		assert_eq!(setup.to_bytes(), [0x80, 0x06, 0x00, 0x01, 0x00, 0x00, 18, 0]);
		assert_eq!(SetupPacket::from_bytes(&setup.to_bytes()), setup);
		assert!(setup.is_device_to_host());
		assert_eq!(setup.recipient(), 0);
		assert_eq!(setup.request_type(), 0);
		assert_eq!(setup.b_request, USB_REQ_GET_DESCRIPTOR);

		let addr = SetupPacket::set_address(5);
		assert_eq!(addr.to_bytes(), [0x00, 0x05, 5, 0, 0, 0, 0, 0]);
		assert!(!addr.is_device_to_host());

		let cfg = SetupPacket::set_configuration(1);
		assert_eq!(cfg.to_bytes(), [0x00, 0x09, 1, 0, 0, 0, 0, 0]);

		let report = SetupPacket::hid_get_descriptor(0, DESC_HID_REPORT, 45);
		assert_eq!(report.bm_request_type, 0x81);
		assert_eq!(report.w_value, 0x2200);
		assert_eq!(report.w_length, 45);

		let proto = SetupPacket::hid_set_protocol(0, 1);
		assert_eq!(proto.bm_request_type, 0x21);
		assert_eq!(proto.b_request, USB_REQ_SET_PROTOCOL);
		assert_eq!(proto.recipient(), 1);
		assert_eq!(proto.request_type(), 1);
		assert_eq!(proto.w_value, 1);

		let idle = SetupPacket::hid_set_idle(2, 125);
		assert_eq!(idle.w_value, 0x7D00);
		assert_eq!(idle.w_index, 2);
	}

	#[test]
	fn device_descriptor_parses_and_round_trips() {
		let mut usb = MockUsb::keyboard();
		let mut bytes = [0u8; DeviceDescriptor::LEN];
		let setup = SetupPacket::get_descriptor(DESC_DEVICE, 0, 0, 18);
		assert_eq!(usb.control(&setup, &mut bytes), Ok(18));
		let device = DeviceDescriptor::parse(&bytes).expect("device");
		assert_eq!(device.bcd_usb, 0x0200);
		assert_eq!(device.max_packet_size0, 8);
		assert_eq!(device.vendor_id, 0x1209);
		assert_eq!(device.product_id, 0x0001);
		assert_eq!(device.num_configurations, 1);
		assert_eq!(device.to_bytes(), bytes);
		// Wrong type or short: refused.
		let mut wrong = bytes;
		wrong[1] = DESC_CONFIGURATION;
		assert_eq!(DeviceDescriptor::parse(&wrong), Err(UsbError::BadDescriptor));
		assert_eq!(
			DeviceDescriptor::parse(&bytes[..17]),
			Err(UsbError::BadDescriptor)
		);
	}

	#[test]
	fn configuration_walk_finds_the_hid_interface_and_endpoint() {
		let mut usb = MockUsb::keyboard();
		let mut buf = [0u8; 64];
		let setup = SetupPacket::get_descriptor(DESC_CONFIGURATION, 0, 0, 34);
		let n = usb.control(&setup, &mut buf).expect("config");
		let config = parse_configuration(&buf[..n]).expect("walk");
		assert_eq!(config.total_length, 34);
		assert_eq!(config.config_value, 1);
		assert_eq!(config.num_interfaces, 1);
		assert_eq!(config.endpoint_count, 1);
		let hid = config.hid.expect("hid descriptor");
		assert_eq!(hid.interface, 0);
		assert_eq!(hid.bcd_hid, 0x0111);
		assert_eq!(hid.report_length, 45);
		assert_eq!(hid.protocol, PROTOCOL_KEYBOARD);
		assert_eq!(config.endpoints[0].address, 0x81);
		assert_eq!(config.endpoints[0].attributes, EP_TRANSFER_INTERRUPT);
		assert_eq!(config.endpoints[0].max_packet, 8);
		assert_eq!(config.endpoints[0].interval, 10);

		// A claimed total longer than the buffer, a zero-length entry and a
		// wrong descriptor type are refused.
		assert_eq!(
			parse_configuration(&buf[..33]),
			Err(UsbError::BadDescriptor)
		);
		let mut truncated = buf;
		truncated[9] = 0;
		assert_eq!(
			parse_configuration(&truncated[..n]),
			Err(UsbError::BadDescriptor)
		);
		let mut wrong = buf;
		wrong[1] = DESC_DEVICE;
		assert_eq!(parse_configuration(&wrong[..n]), Err(UsbError::BadDescriptor));

		// A keyboard-only walk has no HID interface when the class differs.
		let mut other = buf;
		other[9 + 5] = 0x08; // interface class: mass storage
		let walked = parse_configuration(&other[..n]).expect("walk");
		assert!(walked.hid.is_none());
	}

	#[test]
	fn report_descriptor_parses_keyboard_and_mouse_layouts() {
		let keyboard = parse_report_descriptor(&KEYBOARD_REPORT_DESCRIPTOR).expect("keyboard");
		assert_eq!(keyboard.usage_page, 0x0001);
		assert_eq!(keyboard.usage, 0x0006);
		assert_eq!(keyboard.report_id, 0);
		assert_eq!(keyboard.report_bits, 64);
		assert_eq!(keyboard.report_bytes, 8);
		assert!(keyboard.boot_keyboard);
		assert!(!keyboard.boot_mouse);

		let mouse = parse_report_descriptor(&MOUSE_REPORT_DESCRIPTOR).expect("mouse");
		assert_eq!(mouse.usage_page, 0x0001);
		assert_eq!(mouse.usage, 0x0002);
		assert_eq!(mouse.report_bits, 24);
		assert_eq!(mouse.report_bytes, 3);
		assert!(mouse.boot_mouse);
		assert!(!mouse.boot_keyboard);
	}

	#[test]
	fn report_descriptor_refuses_malformed_and_oversized_items() {
		assert_eq!(parse_report_descriptor(&[]), Err(UsbError::BadReportDescriptor));
		// No Input main item.
		assert_eq!(
			parse_report_descriptor(&[0x05, 0x01, 0x09, 0x06]),
			Err(UsbError::BadReportDescriptor)
		);
		// A truncated item (prefix promises one data byte, none follows).
		assert_eq!(parse_report_descriptor(&[0x05]), Err(UsbError::BadReportDescriptor));
		// An Input before any Report Size/Count.
		assert_eq!(
			parse_report_descriptor(&[0x05, 0x01, 0x09, 0x06, 0x81, 0x02]),
			Err(UsbError::BadReportDescriptor)
		);
		// 32 bits x 32 counts = 1024 bits, past the 8-byte report cap.
		assert_eq!(
			parse_report_descriptor(&[
				0x05, 0x01, 0x09, 0x06, 0x75, 0x20, 0x95, 0x20, 0x81, 0x02
			]),
			Err(UsbError::ReportTooLarge)
		);
		// A report id is recorded and the Input is still counted.
		let layout = parse_report_descriptor(&[
			0x05, 0x01, 0x09, 0x06, 0x85, 0x02, 0x75, 0x08, 0x95, 0x08, 0x81, 0x02
		])
		.expect("report id layout");
		assert_eq!(layout.report_id, 2);
		assert_eq!(layout.report_bits, 64);
		// A long item is skipped by its declared length.
		let layout = parse_report_descriptor(&[
			0xFE, 0x02, 0x00, 0xAA, 0xBB, 0x05, 0x01, 0x09, 0x06, 0x75, 0x08, 0x95, 0x06, 0x81,
			0x02
		])
		.expect("long item skipped");
		assert!(layout.boot_keyboard);
		assert_eq!(layout.report_bits, 48);
		// More items than the parser walks is refused.
		let mut many = [0x04u8; 80];
		many[0] = 0x05;
		many[1] = 0x01;
		assert_eq!(parse_report_descriptor(&many), Err(UsbError::BadReportDescriptor));
	}

	#[test]
	fn enumeration_reads_descriptors_and_selects_boot_protocol() {
		let usb = MockUsb::keyboard();
		let device = HidDevice::enumerate(usb).expect("enumerate");
		assert_eq!(device.device().vendor_id, 0x1209);
		assert_eq!(device.device().num_configurations, 1);
		assert_eq!(device.config().config_value, 1);
		assert_eq!(device.layout().boot_keyboard, true);
		assert_eq!(device.layout().report_bytes, 8);
		assert_eq!(device.interface(), 0);
		assert_eq!(device.in_endpoint(), 0x81);
		assert_eq!(device.max_packet(), 8);
		assert_eq!(device.reports(), 0);
		assert!(!device.is_mouse());
		let transport = device.transport();
		assert_eq!(transport.address(), USB_DEVICE_ADDRESS);
		assert_eq!(transport.configuration(), 1);
		assert_eq!(transport.protocol(), 1);
		assert_eq!(transport.idle(), 0);
		assert_eq!(transport.controls(), 8);
		assert_eq!(
			transport.last_setup(),
			Some(SetupPacket::hid_set_idle(0, 0))
		);
	}

	#[test]
	fn keyboard_reports_decode_into_the_input_queue() {
		let mut usb = MockUsb::keyboard();
		usb.push_report(&[0, 0, 0x04, 0, 0, 0, 0, 0]).expect("press");
		usb.push_report(&[0, 0, 0, 0, 0, 0, 0, 0]).expect("release");
		let mut device = HidDevice::enumerate(usb).expect("enumerate");
		let (mut queue, owner) = queue_with_owner();
		assert_eq!(device.poll(&mut queue, owner), Ok(2));
		assert_eq!(queue.pop(), Ok(InputEvent::KeyPress(0x1E)));
		assert_eq!(queue.pop(), Ok(InputEvent::Sync));
		assert_eq!(device.poll(&mut queue, owner), Ok(2));
		assert_eq!(queue.pop(), Ok(InputEvent::KeyRelease(0x1E)));
		assert_eq!(queue.pop(), Ok(InputEvent::Sync));
		assert_eq!(device.reports(), 2);
		// Nothing left to poll.
		assert_eq!(device.poll(&mut queue, owner), Ok(0));
		assert_eq!(device.transport().pending(), 0);
	}

	#[test]
	fn mouse_reports_decode_buttons_motion_and_wheel() {
		let mut usb = MockUsb::mouse();
		usb.push_report(&[0x01, 0x05, 0xFB]).expect("press+move");
		usb.push_report(&[0x00, 0x00, 0x00, 0x01]).expect("wheel");
		let mut device = HidDevice::enumerate(usb).expect("enumerate");
		assert!(device.is_mouse());
		assert_eq!(device.layout().report_bytes, 3);
		let (mut queue, owner) = queue_with_owner();
		assert_eq!(device.poll(&mut queue, owner), Ok(3));
		assert_eq!(
			queue.pop(),
			Ok(InputEvent::PointerButton {
				button: 0,
				pressed: true
			})
		);
		assert_eq!(
			queue.pop(),
			Ok(InputEvent::PointerMotion { dx: 5, dy: -5 })
		);
		assert_eq!(queue.pop(), Ok(InputEvent::Sync));
		assert_eq!(device.poll(&mut queue, owner), Ok(3));
		assert_eq!(
			queue.pop(),
			Ok(InputEvent::PointerButton {
				button: 0,
				pressed: false
			})
		);
		assert_eq!(
			queue.pop(),
			Ok(InputEvent::Wheel {
				axis: crate::Axis::Vertical,
				delta: 1
			})
		);
		assert_eq!(queue.pop(), Ok(InputEvent::Sync));
		assert_eq!(device.transport().protocol(), PROTOCOL_MOUSE);
	}

	#[test]
	fn poll_refuses_short_reports_and_a_read_only_capability() {
		let mut usb = MockUsb::keyboard();
		usb.push_report(&[0, 0]).expect("short");
		let mut device = HidDevice::enumerate(usb).expect("enumerate");
		let (mut queue, owner) = queue_with_owner();
		assert_eq!(
			device.poll(&mut queue, owner),
			Err(UsbError::ShortTransfer)
		);
		// A read-only grant cannot inject decoded events.
		let reader = queue.attenuate(owner, 0x1001, crate::OP_READ).expect("reader");
		let mut transport = *device.transport();
		transport.push_report(&[0, 0, 0x04, 0, 0, 0, 0, 0]).expect("press");
		let mut device = HidDevice::enumerate(transport).expect("enumerate");
		assert_eq!(
			device.poll(&mut queue, reader),
			Err(UsbError::CapabilityDenied)
		);
		assert_eq!(UsbError::ShortTransfer.code(), "JUSB_SHORT_TRANSFER");
		assert_eq!(UsbError::CapabilityDenied.code(), "JUSB_CAPABILITY_DENIED");
	}

	#[test]
	fn enumeration_refuses_a_stalling_or_non_hid_device() {
		let mut stalled = MockUsb::keyboard();
		stalled.set_stall(true);
		assert_eq!(HidDevice::enumerate(stalled).err(), Some(UsbError::Stall));

		// A configuration whose interface is not HID has no HID descriptor.
		let mut plain = MockUsb::keyboard();
		plain.config[9 + 5] = 0x08;
		assert_eq!(
			HidDevice::enumerate(plain).err(),
			Some(UsbError::NoHidInterface)
		);

		// A device descriptor claiming no configuration is refused.
		let mut none = MockUsb::keyboard();
		none.device[17] = 0;
		assert_eq!(
			HidDevice::enumerate(none).err(),
			Some(UsbError::BadDescriptor)
		);

		// A report descriptor length that cuts the descriptor short is refused.
		let mut wrong_len = MockUsb::keyboard();
		let at = 9 + 9 + 7;
		wrong_len.config[at] = 20;
		wrong_len.config[at + 1] = 0;
		assert_eq!(
			HidDevice::enumerate(wrong_len).err(),
			Some(UsbError::BadReportDescriptor)
		);
	}

	#[test]
	fn mock_report_queue_is_bounded() {
		let mut usb = MockUsb::keyboard();
		assert_eq!(usb.push_report(&[0u8; 9]), Err(UsbError::ReportTooLarge));
		for i in 0..MAX_MOCK_REPORTS {
			assert_eq!(usb.push_report(&[i as u8, 2]), Ok(()));
		}
		assert_eq!(usb.pending(), MAX_MOCK_REPORTS);
		assert_eq!(usb.push_report(&[0, 0]), Err(UsbError::QueueFull));
		let mut buf = [0u8; 8];
		assert_eq!(usb.interrupt_in(0x81, &mut buf), Ok(2));
		assert_eq!(buf[..2], [0, 2]);
		assert_eq!(usb.pending(), MAX_MOCK_REPORTS - 1);
		assert_eq!(usb.interrupt_in(0x82, &mut buf), Err(UsbError::Stall));
		assert_eq!(usb.last_setup(), None);
	}
}


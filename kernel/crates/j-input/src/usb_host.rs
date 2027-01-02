//! USB host-controller models (`docs/j-kernel.md` Slice 8, job 00001459).
//!
//! The host-testable register, ring and transfer-descriptor models for the
//! two USB host controllers J brings up: xHCI (USB 3.x — capability and
//! operational registers, 16-byte TRBs with the cycle bit, the producer and
//! consumer ring, slot/endpoint command TRBs and the event TRBs) and OHCI
//! (USB 1.1 — the HCCA, 16-byte endpoint and transfer descriptors). No_std,
//! allocation-free and no MMIO: the kernel HAL reads and writes the real
//! registers and DMAs the rings, while host tests drive the encoders,
//! decoders and ring state; [`crate::usb_hid_driver`] is the class driver
//! above the seam.

use crate::usb_hid_driver::UsbError;

/// Size of one xHCI TRB and one OHCI ED/TD in bytes.
pub const DESCRIPTOR_SIZE: usize = 16;
/// Most TRBs one modelled xHCI ring holds.
pub const MAX_RING: usize = 64;

// ---------------------------------------------------------------- xHCI registers

/// Capability register: CAPLENGTH (byte 0) and HCIVERSION (bytes 2-3).
pub const XHCI_CAP_CAPLENGTH: u64 = 0x00;
/// Capability register: HCSPARAMS1 (MaxSlots, MaxIntrs, MaxPorts).
pub const XHCI_CAP_HCSPARAMS1: u64 = 0x04;
/// Capability register: HCSPARAMS2 (scratchpad counts, ERST Max, IST).
pub const XHCI_CAP_HCSPARAMS2: u64 = 0x08;
/// Capability register: HCSPARAMS3 (latency values).
pub const XHCI_CAP_HCSPARAMS3: u64 = 0x0C;
/// Capability register: HCCPARAMS1 (AC64, CSZ, ERST Max, ...).
pub const XHCI_CAP_HCCPARAMS1: u64 = 0x10;
/// Capability register: DBOFF (doorbell array byte offset).
pub const XHCI_CAP_DBOFF: u64 = 0x14;
/// Capability register: RTOFF (runtime register space byte offset).
pub const XHCI_CAP_RTOFF: u64 = 0x18;
/// Capability register: HCCPARAMS2.
pub const XHCI_CAP_HCCPARAMS2: u64 = 0x1C;

/// Operational register: USBCMD (offsets are from the operational base).
pub const XHCI_OP_USBCMD: u64 = 0x00;
/// Operational register: USBSTS.
pub const XHCI_OP_USBSTS: u64 = 0x04;
/// Operational register: PAGESIZE.
pub const XHCI_OP_PAGESIZE: u64 = 0x08;
/// Operational register: DNCTRL (device notification control).
pub const XHCI_OP_DNCTRL: u64 = 0x14;
/// Operational register: CRCR (command ring control).
pub const XHCI_OP_CRCR: u64 = 0x18;
/// Operational register: DCBAAP (device context base address array pointer).
pub const XHCI_OP_DCBAAP: u64 = 0x30;
/// Operational register: CONFIG (MaxSlotsEn).
pub const XHCI_OP_CONFIG: u64 = 0x38;
/// First port register set, from the operational base.
pub const XHCI_PORT_REGISTER_BASE: u64 = 0x400;
/// Distance between port register sets.
pub const XHCI_PORT_REGISTER_STRIDE: u64 = 0x10;
/// Port register: PORTSC (port status and control).
pub const XHCI_PORT_PORTSC: u64 = 0x00;
/// Port register: PORTPMSC (port power management).
pub const XHCI_PORT_PORTPMSC: u64 = 0x04;
/// Port register: PORTLI (port link info).
pub const XHCI_PORT_PORTLI: u64 = 0x08;

/// Runtime register: MFINDEX (microframe index).
pub const XHCI_RT_MFINDEX: u64 = 0x00;
/// First interrupter register set, from the runtime base.
pub const XHCI_RT_INTERRUPTER0: u64 = 0x20;
/// Interrupter register: IMAN (interrupter management).
pub const XHCI_IR_IMAN: u64 = 0x00;
/// Interrupter register: IMOD (interrupter moderation).
pub const XHCI_IR_IMOD: u64 = 0x04;
/// Interrupter register: ERSTSZ (event ring segment table size).
pub const XHCI_IR_ERSTSZ: u64 = 0x08;
/// Interrupter register: ERSTBA (event ring segment table base address).
pub const XHCI_IR_ERSTBA: u64 = 0x10;
/// Interrupter register: ERDP (event ring dequeue pointer).
pub const XHCI_IR_ERDP: u64 = 0x18;

/// USBCMD: run/stop.
pub const USBCMD_RUN: u32 = 1 << 0;
/// USBCMD: host controller reset.
pub const USBCMD_HCRST: u32 = 1 << 1;
/// USBCMD: interrupt enable.
pub const USBCMD_INTE: u32 = 1 << 2;
/// USBCMD: host system error enable.
pub const USBCMD_HSEE: u32 = 1 << 3;
/// USBCMD: light host controller reset.
pub const USBCMD_LHCRST: u32 = 1 << 7;
/// USBCMD: controller save state.
pub const USBCMD_CSS: u32 = 1 << 8;
/// USBCMD: controller restore state.
pub const USBCMD_CRR: u32 = 1 << 9;
/// USBCMD: wrap event enable.
pub const USBCMD_EWE: u32 = 1 << 10;

/// USBSTS: host controller halted.
pub const USBSTS_HCH: u32 = 1 << 0;
/// USBSTS: host system error.
pub const USBSTS_HSE: u32 = 1 << 2;
/// USBSTS: event interrupt.
pub const USBSTS_EINT: u32 = 1 << 3;
/// USBSTS: port change detect.
pub const USBSTS_PCD: u32 = 1 << 4;
/// USBSTS: save state status.
pub const USBSTS_SSS: u32 = 1 << 8;
/// USBSTS: restore state status.
pub const USBSTS_RSS: u32 = 1 << 9;
/// USBSTS: save/restore error.
pub const USBSTS_SRE: u32 = 1 << 10;
/// USBSTS: controller not ready.
pub const USBSTS_CNR: u32 = 1 << 11;
/// USBSTS: host controller error.
pub const USBSTS_HCE: u32 = 1 << 12;

/// CRCR: ring cycle state.
pub const CRCR_RCS: u32 = 1 << 0;
/// CRCR: command stop.
pub const CRCR_CS: u32 = 1 << 1;
/// CRCR: command abort.
pub const CRCR_CA: u32 = 1 << 2;
/// CRCR: command ring running.
pub const CRCR_CRR: u32 = 1 << 3;

/// PORTSC: current connect status.
pub const PORTSC_CCS: u32 = 1 << 0;
/// PORTSC: port enabled/disabled.
pub const PORTSC_PED: u32 = 1 << 1;
/// PORTSC: over-current active.
pub const PORTSC_OCA: u32 = 1 << 3;
/// PORTSC: port reset.
pub const PORTSC_PR: u32 = 1 << 4;
/// PORTSC: port link state (bits 5-8).
pub const PORTSC_PLS_MASK: u32 = 0x0F << 5;
/// PORTSC: port power.
pub const PORTSC_PP: u32 = 1 << 9;
/// PORTSC: port speed (bits 10-13, shifted).
pub const PORTSC_SPEED_SHIFT: u32 = 10;
/// PORTSC: port speed field.
pub const PORTSC_SPEED_MASK: u32 = 0x0F << PORTSC_SPEED_SHIFT;
/// PORTSC: connect status change.
pub const PORTSC_CSC: u32 = 1 << 17;
/// PORTSC: port enabled/disabled change.
pub const PORTSC_PEC: u32 = 1 << 18;
/// PORTSC: warm port reset change.
pub const PORTSC_WRC: u32 = 1 << 19;
/// PORTSC: over-current change.
pub const PORTSC_OCC: u32 = 1 << 20;
/// PORTSC: port reset change.
pub const PORTSC_PRC: u32 = 1 << 21;
/// PORTSC: port link state change.
pub const PORTSC_PLC: u32 = 1 << 22;
/// PORTSC: port config error change.
pub const PORTSC_CEC: u32 = 1 << 23;
/// PORTSC: every change bit a driver acknowledges by writing 1.
pub const PORTSC_CHANGE_MASK: u32 = PORTSC_CSC
	| PORTSC_PEC
	| PORTSC_WRC
	| PORTSC_OCC
	| PORTSC_PRC
	| PORTSC_PLC
	| PORTSC_CEC;

/// Port speed: full speed (12 Mb/s).
pub const SPEED_FULL: u8 = 1;
/// Port speed: low speed (1.5 Mb/s).
pub const SPEED_LOW: u8 = 2;
/// Port speed: high speed (480 Mb/s).
pub const SPEED_HIGH: u8 = 3;
/// Port speed: SuperSpeed (5 Gb/s).
pub const SPEED_SUPER: u8 = 4;
/// Port speed: SuperSpeedPlus (10 Gb/s).
pub const SPEED_SUPER_PLUS: u8 = 5;

/// The xHCI capability fields a driver reads before it touches a ring.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct XhciCapabilities {
	/// Interface version (HCIVERSION, 0x0110 for xHCI 1.1).
	pub version: u16,
	/// Byte offset of the operational registers (CAPLENGTH).
	pub operational_base: u64,
	/// Device slots the controller supports (1-255).
	pub max_slots: u8,
	/// Interrupters (1-1024, stored in 10 bits plus one).
	pub max_interrupters: u16,
	/// Root hub ports (1-255).
	pub max_ports: u8,
	/// Scratchpad buffers the controller needs.
	pub scratchpad_buffers: u16,
	/// 64-byte contexts (CSZ set) rather than 32-byte ones.
	pub context_size_64: bool,
	/// 64-bit addressing (AC64 set).
	pub address_64: bool,
}

/// Parse the capability registers: `caplength_word` is the CAPLENGTH dword
/// and `hcsparams1`/`hcsparams2`/`hccparams1` their dwords.
pub fn parse_xhci_capabilities(
	caplength_word: u32,
	hcsparams1: u32,
	hcsparams2: u32,
	hccparams1: u32,
) -> Result<XhciCapabilities, UsbError> {
	let base = (caplength_word & 0xFF) as u64;
	let max_slots = (hcsparams1 & 0xFF) as u8;
	let max_ports = ((hcsparams1 >> 24) & 0xFF) as u8;
	if base < 0x20 || base % 4 != 0 || max_slots == 0 || max_ports == 0 {
		return Err(UsbError::BadDescriptor);
	}
	let max_interrupters = ((hcsparams1 >> 8) & 0x7FF) as u16 + 1;
	let scratchpad_low = (hcsparams2 >> 27) & 0x1F;
	let scratchpad_high = (hcsparams2 >> 21) & 0x1F;
	Ok(XhciCapabilities {
		version: ((caplength_word >> 16) & 0xFFFF) as u16,
		operational_base: base,
		max_slots,
		max_interrupters,
		max_ports,
		scratchpad_buffers: ((scratchpad_low << 5) | scratchpad_high) as u16,
		context_size_64: hccparams1 & (1 << 2) != 0,
		address_64: hccparams1 & 1 != 0,
	})
}

/// Byte offset of a port register set in `port` (1-based).
pub fn xhci_port_register_set(op_base: u64, port: u8) -> Result<u64, UsbError> {
	if port == 0 {
		return Err(UsbError::FieldOverflow);
	}
	Ok(op_base + XHCI_PORT_REGISTER_BASE + XHCI_PORT_REGISTER_STRIDE * (port as u64 - 1))
}

/// Doorbell byte offset: slot 0 is the host command doorbell, slot N the
/// device doorbell of device slot N.
pub fn xhci_doorbell(dboff: u32, slot: u8) -> u64 {
	(dboff as u64) + 4 * (slot as u64 + 1)
}

/// True when the controller still runs (USBSTS.HCH clear).
pub fn xhci_running(usbsts: u32) -> bool {
	usbsts & USBSTS_HCH == 0
}

/// True when the controller is ready (USBSTS.CNR clear).
pub fn xhci_ready(usbsts: u32) -> bool {
	usbsts & USBSTS_CNR == 0
}

/// The CRCR value pointing at a 64-byte aligned command ring with `rcs` as
/// the initial ring cycle state.
pub fn xhci_command_ring(ring: u64, rcs: bool) -> Result<u64, UsbError> {
	if ring == 0 || ring % 64 != 0 || ring > 0xFFFF_FFFF_FFFF_FFC0 {
		return Err(UsbError::FieldOverflow);
	}
	Ok((ring & !0x3F) | if rcs { CRCR_RCS as u64 } else { 0 })
}

/// True when a port is connected.
pub fn port_connected(portsc: u32) -> bool {
	portsc & PORTSC_CCS != 0
}

/// True when a port is enabled.
pub fn port_enabled(portsc: u32) -> bool {
	portsc & PORTSC_PED != 0
}

/// The port speed code (0 when disconnected).
pub fn port_speed(portsc: u32) -> u8 {
	((portsc & PORTSC_SPEED_MASK) >> PORTSC_SPEED_SHIFT) as u8
}

/// Link rate of a port speed code in Mb/s (0 for an unknown code).
pub fn port_speed_mbps(speed: u8) -> u32 {
	match speed {
		SPEED_LOW => 1,
		SPEED_FULL => 12,
		SPEED_HIGH => 480,
		SPEED_SUPER => 5_000,
		SPEED_SUPER_PLUS => 10_000,
		_ => 0,
	}
}

/// The change bits a port reports and a driver clears by writing them back.
pub fn port_change_bits(portsc: u32) -> u32 {
	portsc & PORTSC_CHANGE_MASK
}

/// Acknowledge the change bits a port reports (write-1-to-clear).
pub fn port_acknowledge_changes(portsc: u32) -> u32 {
	portsc & !PORTSC_CHANGE_MASK
}

// ---------------------------------------------------------------- xHCI TRBs

/// TRB type: Normal (a transfer data buffer).
pub const TRB_NORMAL: u8 = 0x01;
/// TRB type: Setup Stage (a control transfer's setup packet).
pub const TRB_SETUP_STAGE: u8 = 0x02;
/// TRB type: Data Stage (a control transfer's data buffer).
pub const TRB_DATA_STAGE: u8 = 0x03;
/// TRB type: Status Stage (a control transfer's handshake).
pub const TRB_STATUS_STAGE: u8 = 0x04;
/// TRB type: Isoch (an isochronous transfer).
pub const TRB_ISOCH: u8 = 0x05;
/// TRB type: Link (a ring segment link).
pub const TRB_LINK: u8 = 0x06;
/// TRB type: Event Data.
pub const TRB_EVENT_DATA: u8 = 0x07;
/// TRB type: No-Op (a transfer ring no-op).
pub const TRB_NOOP: u8 = 0x08;
/// TRB type: Enable Slot command.
pub const TRB_ENABLE_SLOT_CMD: u8 = 0x09;
/// TRB type: Disable Slot command.
pub const TRB_DISABLE_SLOT_CMD: u8 = 0x0A;
/// TRB type: Address Device command.
pub const TRB_ADDRESS_DEVICE_CMD: u8 = 0x0B;
/// TRB type: Configure Endpoint command.
pub const TRB_CONFIGURE_ENDPOINT_CMD: u8 = 0x0C;
/// TRB type: Evaluate Context command.
pub const TRB_EVALUATE_CONTEXT_CMD: u8 = 0x0D;
/// TRB type: Reset Endpoint command.
pub const TRB_RESET_ENDPOINT_CMD: u8 = 0x0E;
/// TRB type: Stop Endpoint command.
pub const TRB_STOP_ENDPOINT_CMD: u8 = 0x0F;
/// TRB type: Set TR Dequeue Pointer command.
pub const TRB_SET_DEQUEUE_CMD: u8 = 0x10;
/// TRB type: Reset Device command.
pub const TRB_RESET_DEVICE_CMD: u8 = 0x11;
/// TRB type: No-Op command.
pub const TRB_NOOP_CMD: u8 = 0x17;
/// Event TRB type: Transfer Event.
pub const TRB_TRANSFER_EVENT: u8 = 0x21;
/// Event TRB type: Command Completion Event.
pub const TRB_COMMAND_COMPLETION_EVENT: u8 = 0x22;
/// Event TRB type: Port Status Change Event.
pub const TRB_PORT_STATUS_CHANGE_EVENT: u8 = 0x23;
/// Event TRB type: Host Controller Event.
pub const TRB_HOST_CONTROLLER_EVENT: u8 = 0x27;

/// TRB control: cycle bit.
pub const TRB_CYCLE: u32 = 1 << 0;
/// TRB control: evaluate next TRB.
pub const TRB_ENT: u32 = 1 << 1;
/// TRB control: interrupt on short packet.
pub const TRB_ISP: u32 = 1 << 2;
/// TRB control: no snoop.
pub const TRB_NS: u32 = 1 << 3;
/// TRB control: chain.
pub const TRB_CH: u32 = 1 << 4;
/// TRB control: interrupt on completion.
pub const TRB_IOC: u32 = 1 << 5;
/// TRB control: immediate data.
pub const TRB_IDT: u32 = 1 << 6;
/// TRB control: block event interrupt.
pub const TRB_BEI: u32 = 1 << 9;
/// TRB control: TRB type shift (bits 10-15).
pub const TRB_TYPE_SHIFT: u32 = 10;
/// TRB control: type field.
pub const TRB_TYPE_MASK: u32 = 0x3F << TRB_TYPE_SHIFT;
/// Transfer event/status: completion code shift (bits 24-31).
pub const TRB_COMPLETION_SHIFT: u32 = 24;
/// Setup stage transfer type: no data stage.
pub const SETUP_TRT_NONE: u32 = 0;
/// Setup stage transfer type: OUT data stage.
pub const SETUP_TRT_OUT: u32 = 2;
/// Setup stage transfer type: IN data stage.
pub const SETUP_TRT_IN: u32 = 3;
/// Data stage direction: device-to-host (IN).
pub const DATA_STAGE_DIR_IN: u32 = 1 << 16;

/// Completion code: invalid.
pub const CC_INVALID: u8 = 0;
/// Completion code: success.
pub const CC_SUCCESS: u8 = 1;
/// Completion code: data buffer error.
pub const CC_DATA_BUFFER_ERROR: u8 = 2;
/// Completion code: babble detected.
pub const CC_BABBLE: u8 = 3;
/// Completion code: USB transaction error.
pub const CC_USB_TRANSACTION_ERROR: u8 = 4;
/// Completion code: TRB error.
pub const CC_TRB_ERROR: u8 = 5;
/// Completion code: stall error.
pub const CC_STALL_ERROR: u8 = 6;
/// Completion code: resource error.
pub const CC_RESOURCE_ERROR: u8 = 7;
/// Completion code: bandwidth error.
pub const CC_BANDWIDTH_ERROR: u8 = 8;
/// Completion code: no slots available.
pub const CC_NO_SLOTS: u8 = 9;
/// Completion code: slot not enabled.
pub const CC_SLOT_NOT_ENABLED: u8 = 11;
/// Completion code: endpoint not found.
pub const CC_ENDPOINT_NOT_FOUND: u8 = 12;
/// Completion code: short packet.
pub const CC_SHORT_PACKET: u8 = 13;
/// Completion code: ring underrun.
pub const CC_RING_UNDERRUN: u8 = 14;
/// Completion code: ring overrun.
pub const CC_RING_OVERRUN: u8 = 15;
/// Completion code: parameter error.
pub const CC_PARAMETER_ERROR: u8 = 17;
/// Completion code: context state error.
pub const CC_CONTEXT_STATE_ERROR: u8 = 19;
/// Completion code: event ring full.
pub const CC_EVENT_RING_FULL: u8 = 21;
/// Completion code: command ring stopped.
pub const CC_COMMAND_RING_STOPPED: u8 = 24;
/// Completion code: command aborted.
pub const CC_COMMAND_ABORTED: u8 = 25;
/// Completion code: stopped.
pub const CC_STOPPED: u8 = 26;

/// One 16-byte xHCI Transfer Request Block.
#[derive(Clone, Copy, Debug, PartialEq, Eq, Default)]
pub struct Trb {
	/// Parameter: buffer, context or event pointer.
	pub param: u64,
	/// Status: TRB transfer length, interrupter target or completion code.
	pub status: u32,
	/// Control: cycle bit, flags, TRB type and slot/endpoint id.
	pub control: u32,
}

impl Trb {
	/// Wire length of a TRB.
	pub const SIZE: usize = DESCRIPTOR_SIZE;

	/// Encode the TRB as its 16 little-endian bytes.
	pub fn to_bytes(&self) -> [u8; Trb::SIZE] {
		let mut out = [0u8; Trb::SIZE];
		out[0..8].copy_from_slice(&self.param.to_le_bytes());
		out[8..12].copy_from_slice(&self.status.to_le_bytes());
		out[12..16].copy_from_slice(&self.control.to_le_bytes());
		out
	}

	/// Decode 16 little-endian bytes.
	pub fn from_bytes(bytes: &[u8; Trb::SIZE]) -> Trb {
		Trb {
			param: u64::from_le_bytes([
				bytes[0], bytes[1], bytes[2], bytes[3], bytes[4], bytes[5], bytes[6], bytes[7],
			]),
			status: u32::from_le_bytes([bytes[8], bytes[9], bytes[10], bytes[11]]),
			control: u32::from_le_bytes([bytes[12], bytes[13], bytes[14], bytes[15]]),
		}
	}

	/// The TRB type (bits 10-15 of the control dword).
	pub fn trb_type(&self) -> u8 {
		((self.control & TRB_TYPE_MASK) >> TRB_TYPE_SHIFT) as u8
	}

	/// The cycle bit (bit 0 of the control dword).
	pub fn cycle(&self) -> bool {
		self.control & TRB_CYCLE != 0
	}

	/// Set or clear the cycle bit.
	pub fn set_cycle(&mut self, cycle: bool) {
		if cycle {
			self.control |= TRB_CYCLE;
		}
		else {
			self.control &= !TRB_CYCLE;
		}
	}

	/// A TRB of `trb_type` with the flags and cycle bit given.
	fn typed(trb_type: u8, flags: u32, cycle: bool) -> Trb {
		Trb {
			param: 0,
			status: 0,
			control: flags | ((trb_type as u32) << TRB_TYPE_SHIFT) | if cycle { TRB_CYCLE } else { 0 },
		}
	}

	/// A Normal TRB over `address` with `length` bytes; `ioc` raises an event.
	pub fn normal(address: u64, length: u32, ioc: bool, cycle: bool) -> Trb {
		let mut trb = Trb::typed(TRB_NORMAL, if ioc { TRB_IOC } else { 0 }, cycle);
		trb.param = address;
		trb.status = length & 0x0001_FFFF;
		trb
	}

	/// A Setup Stage TRB carrying the 8 setup bytes (device-to-host when the
	/// request type's direction bit is set), with the transfer type code.
	pub fn setup_stage(setup: [u8; 8], transfer_type: u32, cycle: bool) -> Trb {
		let mut trb = Trb::typed(TRB_SETUP_STAGE, 0, cycle);
		trb.param = u64::from_le_bytes(setup);
		trb.status = 8 | ((transfer_type & 0x3) << 16);
		trb
	}

	/// A Data Stage TRB over `address` with `length` bytes; `dir_in` marks a
	/// device-to-host data stage.
	pub fn data_stage(address: u64, length: u32, dir_in: bool, cycle: bool) -> Trb {
		let flags = if dir_in { DATA_STAGE_DIR_IN } else { 0 };
		let mut trb = Trb::typed(TRB_DATA_STAGE, flags, cycle);
		trb.param = address;
		trb.status = length & 0x0001_FFFF;
		trb
	}

	/// A Status Stage TRB; `dir_in` marks a device-to-host status stage.
	pub fn status_stage(dir_in: bool, cycle: bool) -> Trb {
		let flags = if dir_in { DATA_STAGE_DIR_IN } else { 0 } | TRB_IOC;
		Trb::typed(TRB_STATUS_STAGE, flags, cycle)
	}

	/// A Link TRB to `next`; `toggle_cycle` flips the cycle bit after it.
	pub fn link(next: u64, toggle_cycle: bool, cycle: bool) -> Trb {
		let flags = if toggle_cycle { TRB_ENT << 0 } else { 0 };
		let mut trb = Trb::typed(TRB_LINK, flags, cycle);
		trb.param = next;
		trb
	}

	/// A No-Op command TRB.
	pub fn noop_command(cycle: bool) -> Trb {
		Trb::typed(TRB_NOOP_CMD, 0, cycle)
	}

	/// An Enable Slot command TRB.
	pub fn enable_slot(cycle: bool) -> Trb {
		Trb::typed(TRB_ENABLE_SLOT_CMD, 0, cycle)
	}

	/// An Address Device command TRB for `slot` reading the input context at
	/// `input_context`; `bsr` skips the address stage.
	pub fn address_device(input_context: u64, slot: u8, bsr: bool, cycle: bool) -> Trb {
		let mut trb = Trb::typed(TRB_ADDRESS_DEVICE_CMD, bsr as u32 & 1, cycle);
		trb.param = input_context;
		trb.control |= (slot as u32) << 24;
		trb
	}

	/// A Configure Endpoint command TRB for `slot` reading the input context
	/// at `input_context`; `deconfigure` clears the endpoints instead.
	pub fn configure_endpoint(input_context: u64, slot: u8, deconfigure: bool, cycle: bool) -> Trb {
		let mut trb = Trb::typed(TRB_CONFIGURE_ENDPOINT_CMD, deconfigure as u32 & 1, cycle);
		trb.param = input_context;
		trb.control |= (slot as u32) << 24;
		trb
	}

	/// A Transfer Event TRB for `pointer` with a completion code and the
	/// remaining length, slot and endpoint id.
	pub fn transfer_event(
		pointer: u64,
		completion: u8,
		remaining: u32,
		slot: u8,
		endpoint: u8,
		cycle: bool,
	) -> Trb {
		let mut trb = Trb::typed(TRB_TRANSFER_EVENT, 0, cycle);
		trb.param = pointer;
		trb.status = (remaining & 0x00FF_FFFF) | ((completion as u32) << TRB_COMPLETION_SHIFT);
		trb.control |= ((endpoint & 0x1F) as u32) << 16;
		trb.control |= (slot as u32) << 24;
		trb
	}

	/// A Command Completion Event TRB for the command at `pointer`.
	pub fn command_completion(pointer: u64, completion: u8, slot: u8, cycle: bool) -> Trb {
		let mut trb = Trb::typed(TRB_COMMAND_COMPLETION_EVENT, 0, cycle);
		trb.param = pointer;
		trb.status = (completion as u32) << TRB_COMPLETION_SHIFT;
		trb.control |= (slot as u32) << 24;
		trb
	}

	/// A Port Status Change Event TRB for `port` (1-based).
	pub fn port_status_change(port: u8, cycle: bool) -> Trb {
		let mut trb = Trb::typed(TRB_PORT_STATUS_CHANGE_EVENT, 0, cycle);
		trb.param = (port as u64) << 24;
		trb
	}

	/// The completion code of an event TRB (bits 24-31 of the status dword).
	pub fn completion_code(&self) -> u8 {
		((self.status >> TRB_COMPLETION_SHIFT) & 0xFF) as u8
	}

	/// The remaining transfer length of an event TRB (bits 0-23).
	pub fn transfer_length(&self) -> u32 {
		self.status & 0x00FF_FFFF
	}

	/// The slot id carried by a command/transfer event (bits 24-31).
	pub fn slot_id(&self) -> u8 {
		((self.control >> 24) & 0xFF) as u8
	}

	/// The endpoint id carried by a transfer event (bits 16-20).
	pub fn endpoint_id(&self) -> u8 {
		((self.control >> 16) & 0x1F) as u8
	}

	/// The port id carried by a port status change event (bits 24-31 of the
	/// parameter dword).
	pub fn port_id(&self) -> u8 {
		((self.param >> 24) & 0xFF) as u8
	}
}

/// A bounded xHCI ring of 16-byte TRBs with the producer and consumer cycle
/// states. Producers write the current cycle bit into each TRB and flip it
/// when the enqueue index wraps; the consumer accepts a TRB only while its
/// cycle bit matches its own, and flips when the dequeue index wraps.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct TrbRing {
	slots: [Trb; MAX_RING],
	depth: usize,
	enqueue: usize,
	dequeue: usize,
	producer_cycle: bool,
	consumer_cycle: bool,
	queued: usize,
}

impl TrbRing {
	/// A ring of `depth` TRBs (a power of two from 2 to `MAX_RING`), both
	/// cycle states starting at 1.
	pub fn new(depth: usize) -> Result<TrbRing, UsbError> {
		if depth < 2 || depth > MAX_RING || depth & (depth - 1) != 0 {
			return Err(UsbError::BadRingDepth);
		}
		Ok(TrbRing {
			slots: [Trb::default(); MAX_RING],
			depth,
			enqueue: 0,
			dequeue: 0,
			producer_cycle: true,
			consumer_cycle: true,
			queued: 0,
		})
	}

	/// Usable TRBs before the ring is full.
	pub fn depth(&self) -> usize {
		self.depth
	}

	/// TRBs queued but not yet consumed.
	pub fn len(&self) -> usize {
		self.queued
	}

	/// True when no TRB is queued.
	pub fn is_empty(&self) -> bool {
		self.queued == 0
	}

	/// True when every slot holds an unconsumed TRB.
	pub fn is_full(&self) -> bool {
		self.queued >= self.depth
	}

	/// The cycle bit the producer stamps on the next TRB.
	pub fn producer_cycle(&self) -> bool {
		self.producer_cycle
	}

	/// The cycle bit the consumer expects.
	pub fn consumer_cycle(&self) -> bool {
		self.consumer_cycle
	}

	/// Queue one TRB with the producer's cycle bit; returns its slot index.
	/// A full ring refuses with `QueueFull`.
	pub fn push(&mut self, mut trb: Trb) -> Result<usize, UsbError> {
		if self.is_full() {
			return Err(UsbError::QueueFull);
		}
		let index = self.enqueue;
		trb.set_cycle(self.producer_cycle);
		self.slots[index] = trb;
		self.enqueue += 1;
		if self.enqueue == self.depth {
			self.enqueue = 0;
			self.producer_cycle = !self.producer_cycle;
		}
		self.queued += 1;
		Ok(index)
	}

	/// Consume the TRB at the dequeue index when its cycle bit matches the
	/// consumer's; `None` when the ring is empty for this pass.
	pub fn pop(&mut self) -> Option<Trb> {
		if self.queued == 0 {
			return None;
		}
		let trb = self.slots[self.dequeue];
		if trb.cycle() != self.consumer_cycle {
			return None;
		}
		self.dequeue += 1;
		if self.dequeue == self.depth {
			self.dequeue = 0;
			self.consumer_cycle = !self.consumer_cycle;
		}
		self.queued -= 1;
		Some(trb)
	}

	/// The TRB at slot `index` as stored (for a driver inspecting a ring
	/// without consuming it).
	pub fn peek_at(&self, index: usize) -> Option<Trb> {
		if index >= self.depth {
			None
		}
		else {
			Some(self.slots[index])
		}
	}
}

// ---------------------------------------------------------------- OHCI

/// OHCI register: HcRevision (0x40 for OHCI 1.0).
pub const OHCI_HC_REVISION: u32 = 0x00;
/// OHCI register: HcControl.
pub const OHCI_HC_CONTROL: u32 = 0x04;
/// OHCI register: HcCommandStatus.
pub const OHCI_HC_COMMAND_STATUS: u32 = 0x08;
/// OHCI register: HcInterruptStatus.
pub const OHCI_HC_INTERRUPT_STATUS: u32 = 0x0C;
/// OHCI register: HcInterruptEnable.
pub const OHCI_HC_INTERRUPT_ENABLE: u32 = 0x10;
/// OHCI register: HcInterruptDisable.
pub const OHCI_HC_INTERRUPT_DISABLE: u32 = 0x14;
/// OHCI register: HcHCCA (the host controller communications area).
pub const OHCI_HC_HCCA: u32 = 0x18;
/// OHCI register: HcPeriodCurrentED.
pub const OHCI_HC_PERIOD_CURRENT_ED: u32 = 0x1C;
/// OHCI register: HcControlHeadED.
pub const OHCI_HC_CONTROL_HEAD_ED: u32 = 0x20;
/// OHCI register: HcControlCurrentED.
pub const OHCI_HC_CONTROL_CURRENT_ED: u32 = 0x24;
/// OHCI register: HcBulkHeadED.
pub const OHCI_HC_BULK_HEAD_ED: u32 = 0x28;
/// OHCI register: HcBulkCurrentED.
pub const OHCI_HC_BULK_CURRENT_ED: u32 = 0x2C;
/// OHCI register: HcDoneHead (the most recent completed TD).
pub const OHCI_HC_DONE_HEAD: u32 = 0x30;
/// OHCI register: HcFmInterval.
pub const OHCI_HC_FM_INTERVAL: u32 = 0x34;
/// OHCI register: HcFmRemaining.
pub const OHCI_HC_FM_REMAINING: u32 = 0x38;
/// OHCI register: HcFmNumber (the frame counter).
pub const OHCI_HC_FM_NUMBER: u32 = 0x3C;
/// OHCI register: HcPeriodicStart.
pub const OHCI_HC_PERIODIC_START: u32 = 0x40;
/// OHCI register: HcLSThreshold.
pub const OHCI_HC_LS_THRESHOLD: u32 = 0x44;
/// OHCI register: HcRhDescriptorA.
pub const OHCI_HC_RH_DESCRIPTOR_A: u32 = 0x48;
/// OHCI register: HcRhDescriptorB.
pub const OHCI_HC_RH_DESCRIPTOR_B: u32 = 0x4C;
/// OHCI register: HcRhStatus.
pub const OHCI_HC_RH_STATUS: u32 = 0x50;
/// OHCI register: first root-hub port status (port 1).
pub const OHCI_HC_RH_PORT_STATUS_BASE: u32 = 0x54;

/// HcControl: control and bulk service ratio (bits 0-1).
pub const OHCI_CTRL_CBSR_MASK: u32 = 0x03;
/// HcControl: periodic list enable.
pub const OHCI_CTRL_PLE: u32 = 1 << 2;
/// HcControl: isochronous enable.
pub const OHCI_CTRL_IE: u32 = 1 << 3;
/// HcControl: control list enable.
pub const OHCI_CTRL_CLE: u32 = 1 << 4;
/// HcControl: bulk list enable.
pub const OHCI_CTRL_BLE: u32 = 1 << 5;
/// HcControl: host controller functional state (bits 6-7).
pub const OHCI_CTRL_HCFS_MASK: u32 = 0x03 << 6;
/// HcControl HCFS: reset.
pub const OHCI_HCFS_RESET: u32 = 0x00 << 6;
/// HcControl HCFS: resume.
pub const OHCI_HCFS_RESUME: u32 = 0x01 << 6;
/// HcControl HCFS: operational.
pub const OHCI_HCFS_OPERATIONAL: u32 = 0x02 << 6;
/// HcControl HCFS: suspend.
pub const OHCI_HCFS_SUSPEND: u32 = 0x03 << 6;

/// HcCommandStatus: host controller reset.
pub const OHCI_CMD_HCR: u32 = 1 << 0;
/// HcCommandStatus: control list filled.
pub const OHCI_CMD_CLF: u32 = 1 << 1;
/// HcCommandStatus: bulk list filled.
pub const OHCI_CMD_BLF: u32 = 1 << 2;
/// HcCommandStatus: ownership change request.
pub const OHCI_CMD_OCR: u32 = 1 << 3;

/// HcInterruptStatus/Enable: scheduling overrun.
pub const OHCI_INT_SO: u32 = 1 << 0;
/// HcInterruptStatus/Enable: writeback done head.
pub const OHCI_INT_WDH: u32 = 1 << 1;
/// HcInterruptStatus/Enable: start of frame.
pub const OHCI_INT_SF: u32 = 1 << 2;
/// HcInterruptStatus/Enable: resume detected.
pub const OHCI_INT_RD: u32 = 1 << 3;
/// HcInterruptStatus/Enable: unrecoverable error.
pub const OHCI_INT_UE: u32 = 1 << 4;
/// HcInterruptStatus/Enable: frame number overflow.
pub const OHCI_INT_FNO: u32 = 1 << 5;
/// HcInterruptStatus/Enable: root hub status change.
pub const OHCI_INT_RHSC: u32 = 1 << 6;
/// HcInterruptStatus/Enable: ownership change.
pub const OHCI_INT_OC: u32 = 1 << 30;
/// HcInterruptStatus/Enable: master interrupt enable.
pub const OHCI_INT_MI: u32 = 1 << 31;

/// HcRhPortStatus: current connect status.
pub const OHCI_PORT_CCS: u32 = 1 << 0;
/// HcRhPortStatus: port enable status.
pub const OHCI_PORT_PES: u32 = 1 << 1;
/// HcRhPortStatus: port suspend status.
pub const OHCI_PORT_PSS: u32 = 1 << 2;
/// HcRhPortStatus: port over-current indicator.
pub const OHCI_PORT_POCI: u32 = 1 << 3;
/// HcRhPortStatus: port reset status.
pub const OHCI_PORT_PRS: u32 = 1 << 4;
/// HcRhPortStatus: port power status.
pub const OHCI_PORT_PPS: u32 = 1 << 8;
/// HcRhPortStatus: low-speed device attached.
pub const OHCI_PORT_LSDA: u32 = 1 << 9;
/// HcRhPortStatus: connect status change.
pub const OHCI_PORT_CSC: u32 = 1 << 16;
/// HcRhPortStatus: port enable status change.
pub const OHCI_PORT_PESC: u32 = 1 << 17;
/// HcRhPortStatus: port suspend status change.
pub const OHCI_PORT_PSSC: u32 = 1 << 18;
/// HcRhPortStatus: port over-current indicator change.
pub const OHCI_PORT_OCIC: u32 = 1 << 19;
/// HcRhPortStatus: port reset status change.
pub const OHCI_PORT_PRSC: u32 = 1 << 20;

/// HCCA size in bytes (256-byte aligned).
pub const OHCI_HCCA_SIZE: usize = 0x100;
/// Interrupt table entries at the start of the HCCA.
pub const OHCI_HCCA_INTERRUPT_TABLE: usize = 32;
/// Offset of the frame number in the HCCA.
pub const OHCI_HCCA_FRAME_NUMBER: usize = 0x80;
/// Offset of the done head in the HCCA.
pub const OHCI_HCCA_DONE_HEAD: usize = 0x84;

/// OHCI completion code: no error.
pub const OHCI_CC_NO_ERROR: u8 = 0x0;
/// OHCI completion code: CRC error.
pub const OHCI_CC_CRC: u8 = 0x1;
/// OHCI completion code: bit stuffing violation.
pub const OHCI_CC_BIT_STUFFING: u8 = 0x2;
/// OHCI completion code: data toggle mismatch.
pub const OHCI_CC_DATA_TOGGLE_MISMATCH: u8 = 0x3;
/// OHCI completion code: stall.
pub const OHCI_CC_STALL: u8 = 0x4;
/// OHCI completion code: device not responding.
pub const OHCI_CC_DEVICE_NOT_RESPONDING: u8 = 0x5;
/// OHCI completion code: PID check failure.
pub const OHCI_CC_PID_CHECK_FAILURE: u8 = 0x6;
/// OHCI completion code: unexpected PID.
pub const OHCI_CC_UNEXPECTED_PID: u8 = 0x7;
/// OHCI completion code: data overrun.
pub const OHCI_CC_DATA_OVERRUN: u8 = 0x8;
/// OHCI completion code: data underrun (a short packet).
pub const OHCI_CC_DATA_UNDERRUN: u8 = 0x9;
/// OHCI completion code: buffer overrun.
pub const OHCI_CC_BUFFER_OVERRUN: u8 = 0xA;
/// OHCI completion code: buffer underrun.
pub const OHCI_CC_BUFFER_UNDERRUN: u8 = 0xB;
/// OHCI completion code: not accessed.
pub const OHCI_CC_NOT_ACCESSED: u8 = 0xC;

/// TD direction/PID: SETUP.
pub const OHCI_PID_SETUP: u8 = 0;
/// TD direction/PID: OUT.
pub const OHCI_PID_OUT: u8 = 1;
/// TD direction/PID: IN.
pub const OHCI_PID_IN: u8 = 2;

/// True when HcControl is in the operational state.
pub fn ohci_operational(control: u32) -> bool {
	control & OHCI_CTRL_HCFS_MASK == OHCI_HCFS_OPERATIONAL
}

/// True when a root-hub port reports a connected device.
pub fn ohci_port_connected(port_status: u32) -> bool {
	port_status & OHCI_PORT_CCS != 0
}

/// True when the attached device is low speed (1.5 Mb/s).
pub fn ohci_port_low_speed(port_status: u32) -> bool {
	port_status & OHCI_PORT_LSDA != 0
}

/// One 16-byte OHCI Endpoint Descriptor: next ED, tail and head TD pointers
/// and the info word carrying the function address, endpoint number,
/// direction, speed, skip/format bits and maximum packet size.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct OhciEd {
	/// Next endpoint descriptor in the list (0 terminates the list).
	pub next_ed: u32,
	/// Tail TD of this endpoint's transfer list.
	pub tail_p: u32,
	/// Head TD of this endpoint's transfer list; bits 0-2 hold halted,
	/// data-toggle-carry and data-toggle.
	pub head_p: u32,
	/// Info word: function address, endpoint, direction, speed, skip,
	/// format and maximum packet size.
	pub info: u32,
}

impl OhciEd {
	/// Wire length of an ED.
	pub const SIZE: usize = DESCRIPTOR_SIZE;

	/// Build an endpoint descriptor; `speed` 0 is full speed and 1 is low
	/// speed. A function address above 127, an endpoint above 15 or a
	/// maximum packet above 0x7FF is refused.
	pub fn new(
		function_address: u8,
		endpoint: u8,
		dir_in: bool,
		speed: u8,
		max_packet: u16,
		next_ed: u32,
	) -> Result<OhciEd, UsbError> {
		if function_address > 0x7F
			|| endpoint > 0x0F
			|| speed > 0x01
			|| max_packet > 0x7FF
			|| next_ed % 16 != 0
		{
			return Err(UsbError::FieldOverflow);
		}
		let info = (function_address as u32)
			| ((endpoint as u32) << 7)
			| (if dir_in { 1u32 << 11 } else { 0 })
			| ((speed as u32) << 12)
			| ((max_packet as u32) << 16);
		Ok(OhciEd {
			next_ed,
			tail_p: 0,
			head_p: 0,
			info,
		})
	}

	/// Encode the ED as its 16 little-endian bytes.
	pub fn to_bytes(&self) -> [u8; OhciEd::SIZE] {
		let mut out = [0u8; OhciEd::SIZE];
		out[0..4].copy_from_slice(&self.next_ed.to_le_bytes());
		out[4..8].copy_from_slice(&self.tail_p.to_le_bytes());
		out[8..12].copy_from_slice(&self.head_p.to_le_bytes());
		out[12..16].copy_from_slice(&self.info.to_le_bytes());
		out
	}

	/// Decode 16 little-endian bytes.
	pub fn from_bytes(bytes: &[u8; OhciEd::SIZE]) -> OhciEd {
		OhciEd {
			next_ed: u32::from_le_bytes([bytes[0], bytes[1], bytes[2], bytes[3]]),
			tail_p: u32::from_le_bytes([bytes[4], bytes[5], bytes[6], bytes[7]]),
			head_p: u32::from_le_bytes([bytes[8], bytes[9], bytes[10], bytes[11]]),
			info: u32::from_le_bytes([bytes[12], bytes[13], bytes[14], bytes[15]]),
		}
	}

	/// The function address (bits 0-6 of info).
	pub fn function_address(&self) -> u8 {
		(self.info & 0x7F) as u8
	}

	/// The endpoint number (bits 7-10 of info).
	pub fn endpoint(&self) -> u8 {
		((self.info >> 7) & 0x0F) as u8
	}

	/// True for an IN endpoint (D bit 11 of info).
	pub fn dir_in(&self) -> bool {
		self.info & (1 << 11) != 0
	}

	/// The speed code (S bits 12-13 of info: 0 full, 1 low).
	pub fn speed(&self) -> u8 {
		((self.info >> 12) & 0x03) as u8
	}

	/// True when the endpoint is skipped (K bit 14 of info).
	pub fn skip(&self) -> bool {
		self.info & (1 << 14) != 0
	}

	/// True for a general-TD format endpoint (F bit 15 of info).
	pub fn isochronous(&self) -> bool {
		self.info & (1 << 15) != 0
	}

	/// The maximum packet size (bits 16-26 of info).
	pub fn max_packet(&self) -> u16 {
		((self.info >> 16) & 0x7FF) as u16
	}

	/// True when the endpoint is halted (bit 0 of head_p).
	pub fn halted(&self) -> bool {
		self.head_p & 1 != 0
	}

	/// True when the data toggle carries across transfers (bit 1 of head_p).
	pub fn toggle_carry(&self) -> bool {
		self.head_p & 2 != 0
	}

	/// The endpoint data toggle (bit 2 of head_p).
	pub fn toggle(&self) -> bool {
		self.head_p & 4 != 0
	}

	/// Mark the endpoint halted.
	pub fn halt(&mut self) {
		self.head_p |= 1;
	}
}

/// One 16-byte OHCI Transfer Descriptor: next TD, current buffer pointer,
/// buffer end and the info word (completion code, error count, toggle,
/// delay interrupt, direction/PID and buffer-rounding bit).
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct OhciTd {
	/// Next TD in the endpoint's list (0 terminates the list).
	pub next_td: u32,
	/// Current buffer pointer (where the next byte transfers).
	pub cbp: u32,
	/// One past the last byte of the buffer.
	pub buffer_end: u32,
	/// Info word: completion code (bits 28-31), error count (26-27),
	/// toggle (24-25), delay interrupt (21-23), direction/PID (19-20),
	/// buffer rounding (bit 18).
	pub info: u32,
}

impl OhciTd {
	/// Wire length of a TD.
	pub const SIZE: usize = DESCRIPTOR_SIZE;

	/// Build a transfer descriptor over `buffer` with `length` bytes; `pid`
	/// is `OHCI_PID_SETUP`/`OUT`/`IN`.
	pub fn new(
		buffer: u32,
		length: u32,
		pid: u8,
		delay_interrupt: u8,
		toggle: u8,
	) -> Result<OhciTd, UsbError> {
		if pid > 0x02 || delay_interrupt > 0x07 || toggle > 0x03 {
			return Err(UsbError::FieldOverflow);
		}
		let end = buffer.checked_add(length).ok_or(UsbError::FieldOverflow)?;
		let info = ((toggle as u32) << 24)
			| ((delay_interrupt as u32) << 21)
			| ((pid as u32) << 19)
			| ((OHCI_CC_NOT_ACCESSED as u32) << 28);
		Ok(OhciTd {
			next_td: 0,
			cbp: buffer,
			buffer_end: end,
			info,
		})
	}

	/// Encode the TD as its 16 little-endian bytes.
	pub fn to_bytes(&self) -> [u8; OhciTd::SIZE] {
		let mut out = [0u8; OhciTd::SIZE];
		out[0..4].copy_from_slice(&self.next_td.to_le_bytes());
		out[4..8].copy_from_slice(&self.cbp.to_le_bytes());
		out[8..12].copy_from_slice(&self.buffer_end.to_le_bytes());
		out[12..16].copy_from_slice(&self.info.to_le_bytes());
		out
	}

	/// Decode 16 little-endian bytes.
	pub fn from_bytes(bytes: &[u8; OhciTd::SIZE]) -> OhciTd {
		OhciTd {
			next_td: u32::from_le_bytes([bytes[0], bytes[1], bytes[2], bytes[3]]),
			cbp: u32::from_le_bytes([bytes[4], bytes[5], bytes[6], bytes[7]]),
			buffer_end: u32::from_le_bytes([bytes[8], bytes[9], bytes[10], bytes[11]]),
			info: u32::from_le_bytes([bytes[12], bytes[13], bytes[14], bytes[15]]),
		}
	}

	/// The completion code (bits 28-31 of info).
	pub fn completion_code(&self) -> u8 {
		((self.info >> 28) & 0x0F) as u8
	}

	/// The error count (bits 26-27 of info).
	pub fn error_count(&self) -> u8 {
		((self.info >> 26) & 0x03) as u8
	}

	/// The data toggle (bits 24-25 of info).
	pub fn toggle(&self) -> u8 {
		((self.info >> 24) & 0x03) as u8
	}

	/// The delay-interrupt count (bits 21-23 of info).
	pub fn delay_interrupt(&self) -> u8 {
		((self.info >> 21) & 0x07) as u8
	}

	/// The direction/PID (bits 19-20 of info).
	pub fn pid(&self) -> u8 {
		((self.info >> 19) & 0x03) as u8
	}

	/// True when the buffer-rounding bit (18) is set.
	pub fn round_buffer(&self) -> bool {
		self.info & (1 << 18) != 0
	}

	/// Bytes still to transfer (`buffer_end - cbp`).
	pub fn remaining(&self) -> u32 {
		self.buffer_end.wrapping_sub(self.cbp)
	}

	/// Mark the TD completed with `code` and with `remaining` bytes left.
	pub fn complete(&mut self, code: u8, remaining: u32) {
		self.info = (self.info & 0x0FFF_FFFF) | (((code as u32) & 0x0F) << 28);
		self.cbp = self.buffer_end.wrapping_sub(remaining);
	}

	/// True when the TD completed without error.
	pub fn succeeded(&self) -> bool {
		self.completion_code() == OHCI_CC_NO_ERROR
	}
}

/// Offsets into the 256-byte OHCI HCCA: the frame number and done head words
/// the host controller writes and the driver reads each frame.
pub fn ohci_hcca_done_head(hcca: &[u8; OHCI_HCCA_SIZE]) -> u32 {
	u32::from_le_bytes([
		hcca[OHCI_HCCA_DONE_HEAD],
		hcca[OHCI_HCCA_DONE_HEAD + 1],
		hcca[OHCI_HCCA_DONE_HEAD + 2],
		hcca[OHCI_HCCA_DONE_HEAD + 3],
	])
}

/// The frame number the host controller last wrote into the HCCA.
pub fn ohci_hcca_frame_number(hcca: &[u8; OHCI_HCCA_SIZE]) -> u16 {
	u16::from_le_bytes([
		hcca[OHCI_HCCA_FRAME_NUMBER],
		hcca[OHCI_HCCA_FRAME_NUMBER + 1],
	])
}

/// The interrupt-table slot (0-31) a frame number belongs to.
pub fn ohci_interrupt_slot(frame: u16) -> usize {
	(frame as usize) % OHCI_HCCA_INTERRUPT_TABLE
}

#[cfg(test)]
mod tests {
	use super::*;

	#[test]
	fn xhci_capabilities_parse_and_refuse_bad_ones() {
		let caplength = 0x0110_0040u32; // version 1.1, operational base 0x40
		let hcsparams1 = (4u32 << 24) | (1u32 << 8) | 16; // 4 ports, 2 intrs, 16 slots
		let hcsparams2 = (2u32 << 27) | (5u32 << 21); // 2 + 5*32? low part 2, high part 5
		let hccparams1 = 0b101u32; // AC64 and CSZ
		let caps = parse_xhci_capabilities(caplength, hcsparams1, hcsparams2, hccparams1)
			.expect("caps");
		assert_eq!(caps.version, 0x0110);
		assert_eq!(caps.operational_base, 0x40);
		assert_eq!(caps.max_slots, 16);
		assert_eq!(caps.max_interrupters, 2);
		assert_eq!(caps.max_ports, 4);
		assert_eq!(caps.scratchpad_buffers, (2 << 5) | 5);
		assert!(caps.context_size_64);
		assert!(caps.address_64);

		// A base under 0x20, unaligned, zero slots or zero ports is refused.
		assert_eq!(
			parse_xhci_capabilities(0x0110_0010, hcsparams1, 0, 0),
			Err(UsbError::BadDescriptor)
		);
		assert_eq!(
			parse_xhci_capabilities(0x0110_0042, hcsparams1, 0, 0),
			Err(UsbError::BadDescriptor)
		);
		assert_eq!(
			parse_xhci_capabilities(0x0110_0040, 0, 0, 0),
			Err(UsbError::BadDescriptor)
		);
		assert_eq!(
			parse_xhci_capabilities(0x0110_0040, 16, 0, 0),
			Err(UsbError::BadDescriptor)
		);
	}

	#[test]
	fn xhci_registers_and_port_status_helpers() {
		// Port 1 sits at 0x400 from the operational base, port 2 at 0x410.
		assert_eq!(xhci_port_register_set(0x40, 1), Ok(0x440));
		assert_eq!(xhci_port_register_set(0x40, 2), Ok(0x450));
		assert_eq!(
			xhci_port_register_set(0x40, 0),
			Err(UsbError::FieldOverflow)
		);
		// Doorbell 0 is the command doorbell at DBOFF, slot N at DBOFF+4*(N+1).
		assert_eq!(xhci_doorbell(0x2000, 0), 0x2004);
		assert_eq!(xhci_doorbell(0x2000, 3), 0x2010);

		assert!(xhci_running(0));
		assert!(!xhci_running(USBSTS_HCH));
		assert!(xhci_ready(0));
		assert!(!xhci_ready(USBSTS_CNR));

		// A command ring must be non-zero and 64-byte aligned; RCS rides low.
		assert_eq!(xhci_command_ring(0x1000, true), Ok(0x1001));
		assert_eq!(xhci_command_ring(0x1000, false), Ok(0x1000));
		assert_eq!(
			xhci_command_ring(0x1001, true),
			Err(UsbError::FieldOverflow)
		);
		assert_eq!(xhci_command_ring(0, true), Err(UsbError::FieldOverflow));

		// A connected high-speed port reports its speed, link rate and
		// change bits; acknowledging clears only the changes.
		let portsc = PORTSC_CCS
			| PORTSC_PED
			| (SPEED_HIGH as u32) << PORTSC_SPEED_SHIFT
			| PORTSC_CSC
			| PORTSC_PRC;
		assert!(port_connected(portsc));
		assert!(port_enabled(portsc));
		assert_eq!(port_speed(portsc), SPEED_HIGH);
		assert_eq!(port_speed_mbps(SPEED_HIGH), 480);
		assert_eq!(port_speed_mbps(SPEED_SUPER), 5_000);
		assert_eq!(port_speed_mbps(SPEED_SUPER_PLUS), 10_000);
		assert_eq!(port_speed_mbps(SPEED_LOW), 1);
		assert_eq!(port_speed_mbps(0), 0);
		assert_eq!(port_change_bits(portsc), PORTSC_CSC | PORTSC_PRC);
		let cleared = port_acknowledge_changes(portsc);
		assert_eq!(port_change_bits(cleared), 0);
		assert!(port_connected(cleared));
		assert!(!port_connected(0));
	}

	#[test]
	fn xhci_trbs_encode_decode_and_read_their_fields() {
		// Normal TRB: address, length, IOC and cycle bit.
		let normal = Trb::normal(0x1000, 8, true, true);
		assert_eq!(normal.trb_type(), TRB_NORMAL);
		assert_eq!(normal.param, 0x1000);
		assert_eq!(normal.status, 8);
		assert!(normal.cycle());
		assert!(normal.control & TRB_IOC != 0);
		let bytes = normal.to_bytes();
		assert_eq!(bytes[12], 0x01 | (1 << 5));
		assert_eq!(bytes[13], TRB_NORMAL << 2);
		assert_eq!(Trb::from_bytes(&bytes), normal);

		// Setup Stage: the 8 setup bytes live in the parameter dword.
		let setup = [0x80u8, 0x06, 0x00, 0x01, 0x00, 0x00, 18, 0];
		let stage = Trb::setup_stage(setup, SETUP_TRT_IN, true);
		assert_eq!(stage.trb_type(), TRB_SETUP_STAGE);
		assert_eq!(stage.param, u64::from_le_bytes(setup));
		assert_eq!(stage.status, 8 | (SETUP_TRT_IN << 16));

		// Data and status stages carry the direction bit.
		let data = Trb::data_stage(0x2000, 18, true, true);
		assert_eq!(data.trb_type(), TRB_DATA_STAGE);
		assert!(data.control & DATA_STAGE_DIR_IN != 0);
		assert_eq!(data.status, 18);
		let status = Trb::status_stage(true, false);
		assert_eq!(status.trb_type(), TRB_STATUS_STAGE);
		assert!(!status.cycle());
		assert!(status.control & TRB_IOC != 0);

		// Commands: enable slot, address device and configure endpoint.
		let enable = Trb::enable_slot(true);
		assert_eq!(enable.trb_type(), TRB_ENABLE_SLOT_CMD);
		let address = Trb::address_device(0x3000, 1, false, true);
		assert_eq!(address.trb_type(), TRB_ADDRESS_DEVICE_CMD);
		assert_eq!(address.slot_id(), 1);
		assert_eq!(address.param, 0x3000);
		let configure = Trb::configure_endpoint(0x3000, 1, true, true);
		assert_eq!(configure.trb_type(), TRB_CONFIGURE_ENDPOINT_CMD);
		assert_eq!(configure.slot_id(), 1);
		assert!(configure.control & 1 != 0);
		let noop = Trb::noop_command(true);
		assert_eq!(noop.trb_type(), TRB_NOOP_CMD);

		// Events: transfer event carries slot, endpoint, completion code and
		// remaining length; a command completion carries its slot; a port
		// status change carries the port id.
		let event = Trb::transfer_event(0x1000, CC_SHORT_PACKET, 3, 2, 3, true);
		assert_eq!(event.trb_type(), TRB_TRANSFER_EVENT);
		assert_eq!(event.completion_code(), CC_SHORT_PACKET);
		assert_eq!(event.transfer_length(), 3);
		assert_eq!(event.slot_id(), 2);
		assert_eq!(event.endpoint_id(), 3);
		assert_eq!(event.param, 0x1000);
		let done = Trb::command_completion(0x3000, CC_SUCCESS, 1, true);
		assert_eq!(done.trb_type(), TRB_COMMAND_COMPLETION_EVENT);
		assert_eq!(done.completion_code(), CC_SUCCESS);
		assert_eq!(done.slot_id(), 1);
		let change = Trb::port_status_change(4, true);
		assert_eq!(change.trb_type(), TRB_PORT_STATUS_CHANGE_EVENT);
		assert_eq!(change.port_id(), 4);

		// A link TRB points at the next segment and carries the toggle bit.
		let link = Trb::link(0x4000, true, true);
		assert_eq!(link.trb_type(), TRB_LINK);
		assert_eq!(link.param, 0x4000);
		assert!(link.control & TRB_ENT != 0);
	}

	#[test]
	fn trb_ring_wraps_and_flips_the_cycle_bit() {
		assert_eq!(TrbRing::new(0).err(), Some(UsbError::BadRingDepth));
		assert_eq!(TrbRing::new(1).err(), Some(UsbError::BadRingDepth));
		assert_eq!(TrbRing::new(3).err(), Some(UsbError::BadRingDepth));
		assert_eq!(
			TrbRing::new(MAX_RING * 2).err(),
			Some(UsbError::BadRingDepth)
		);
		let mut ring = TrbRing::new(4).expect("ring");
		assert_eq!(ring.depth(), 4);
		assert!(ring.is_empty());
		assert!(ring.producer_cycle());
		assert!(ring.consumer_cycle());
		assert_eq!(ring.pop(), None);

		// Fill the ring: four TRBs stamped with cycle 1, then the producer
		// wraps and flips its cycle bit; a fifth push is refused.
		for i in 0..4u64 {
			assert_eq!(ring.push(Trb::normal(0x1000 + i * 8, 8, true, false)), Ok(i as usize));
		}
		assert!(ring.is_full());
		assert!(!ring.producer_cycle());
		assert_eq!(ring.len(), 4);
		assert_eq!(ring.push(Trb::noop_command(true)), Err(UsbError::QueueFull));
		assert!(ring.peek_at(0).expect("slot 0").cycle());

		// The consumer drains them in order, all stamped cycle 1.
		for i in 0..4u64 {
			let trb = ring.pop().expect("trb");
			assert_eq!(trb.param, 0x1000 + i * 8);
			assert!(trb.cycle());
		}
		assert!(ring.is_empty());
		assert_eq!(ring.pop(), None);
		// After the consumer wrapped, its cycle bit is 0 and the next TRBs
		// are stamped 0.
		assert!(!ring.consumer_cycle());
		assert_eq!(ring.push(Trb::noop_command(true)), Ok(0));
		let trb = ring.pop().expect("second pass TRB");
		assert!(!trb.cycle());
		assert_eq!(ring.producer_cycle(), false);

		// A partial ring keeps its order across the wrap.
		let mut small = TrbRing::new(2).expect("small");
		small.push(Trb::normal(0x100, 1, false, true)).expect("a");
		small.push(Trb::normal(0x200, 2, false, true)).expect("b");
		assert_eq!(small.pop().expect("a").param, 0x100);
		small.push(Trb::normal(0x300, 3, false, true)).expect("c");
		assert_eq!(small.pop().expect("b").param, 0x200);
		assert_eq!(small.pop().expect("c").param, 0x300);
		assert_eq!(small.len(), 0);
	}

	#[test]
	fn ohci_control_and_port_helpers() {
		assert!(ohci_operational(OHCI_HCFS_OPERATIONAL));
		assert!(!ohci_operational(OHCI_HCFS_RESET));
		assert!(!ohci_operational(OHCI_HCFS_SUSPEND));
		assert_eq!(OHCI_HCFS_OPERATIONAL, 0x80);
		// Control list, bulk list and periodic list enables are separate bits.
		let control = OHCI_HCFS_OPERATIONAL | OHCI_CTRL_CLE | OHCI_CTRL_BLE | OHCI_CTRL_PLE;
		assert_eq!(control & OHCI_CTRL_HCFS_MASK, OHCI_HCFS_OPERATIONAL);
		assert!(control & OHCI_CTRL_CLE != 0);
		assert!(control & OHCI_CTRL_BLE != 0);
		assert!(control & OHCI_CTRL_PLE != 0);
		assert_eq!(OHCI_CMD_HCR, 1);
		assert_eq!(OHCI_CMD_CLF, 2);
		assert_eq!(OHCI_CMD_BLF, 4);
		assert_eq!(OHCI_INT_WDH, 2);
		assert_eq!(OHCI_INT_RHSC, 1 << 6);
		assert_eq!(OHCI_INT_MI, 1 << 31);

		// A full-speed port with a device attached.
		let port = OHCI_PORT_CCS | OHCI_PORT_PES | OHCI_PORT_PPS;
		assert!(ohci_port_connected(port));
		assert!(!ohci_port_low_speed(port));
		assert!(ohci_port_low_speed(OHCI_PORT_CCS | OHCI_PORT_LSDA));
		assert!(!ohci_port_connected(OHCI_PORT_PPS));
	}

	#[test]
	fn ohci_endpoint_descriptor_round_trips_and_validates() {
		// An interrupt IN endpoint: function 2, endpoint 1, full speed, 8-byte packets.
		let mut ed = OhciEd::new(2, 1, true, 0, 8, 0x100).expect("ed");
		assert_eq!(ed.function_address(), 2);
		assert_eq!(ed.endpoint(), 1);
		assert!(ed.dir_in());
		assert_eq!(ed.speed(), 0);
		assert_eq!(ed.max_packet(), 8);
		assert!(!ed.skip());
		assert!(!ed.isochronous());
		assert!(!ed.halted());
		assert!(!ed.toggle());
		assert!(!ed.toggle_carry());
		let bytes = ed.to_bytes();
		assert_eq!(OhciEd::from_bytes(&bytes), ed);

		// A low-speed OUT endpoint on function 127 with the largest packet.
		let other = OhciEd::new(127, 15, false, 1, 0x7FF, 0).expect("other");
		assert_eq!(other.function_address(), 127);
		assert_eq!(other.endpoint(), 15);
		assert!(!other.dir_in());
		assert_eq!(other.speed(), 1);
		assert_eq!(other.max_packet(), 0x7FF);
		assert_eq!(OhciEd::from_bytes(&other.to_bytes()), other);

		ed.halt();
		assert!(ed.halted());
		assert_eq!(OhciEd::from_bytes(&ed.to_bytes()).halted(), true);

		// Out-of-range fields and an unaligned next-ED are refused.
		assert_eq!(OhciEd::new(128, 0, false, 0, 8, 0).err(), Some(UsbError::FieldOverflow));
		assert_eq!(OhciEd::new(1, 16, false, 0, 8, 0).err(), Some(UsbError::FieldOverflow));
		assert_eq!(OhciEd::new(1, 0, false, 2, 8, 0).err(), Some(UsbError::FieldOverflow));
		assert_eq!(OhciEd::new(1, 0, false, 0, 0x800, 0).err(), Some(UsbError::FieldOverflow));
		assert_eq!(OhciEd::new(1, 0, false, 0, 8, 8).err(), Some(UsbError::FieldOverflow));
	}

	#[test]
	fn ohci_transfer_descriptor_completes_and_reports_remaining() {
		// An 8-byte IN transfer at 0x4000; a fresh TD is NotAccessed.
		let mut td = OhciTd::new(0x4000, 8, OHCI_PID_IN, 0, 1).expect("td");
		assert_eq!(td.pid(), OHCI_PID_IN);
		assert_eq!(td.delay_interrupt(), 0);
		assert_eq!(td.toggle(), 1);
		assert_eq!(td.remaining(), 8);
		assert_eq!(td.completion_code(), OHCI_CC_NOT_ACCESSED);
		assert!(!td.succeeded());
		assert_eq!(OhciTd::from_bytes(&td.to_bytes()), td);

		// A completed TD with a short packet: 5 of 8 bytes arrived, code
		// data-underrun, buffer pointer advanced by 3.
		td.complete(OHCI_CC_DATA_UNDERRUN, 3);
		assert_eq!(td.completion_code(), OHCI_CC_DATA_UNDERRUN);
		assert_eq!(td.remaining(), 3);
		assert_eq!(td.cbp, 0x4005);
		assert!(!td.succeeded());

		// A TD that finishes cleanly leaves zero bytes and reports success.
		let mut done = OhciTd::new(0x5000, 8, OHCI_PID_SETUP, 1, 0).expect("setup td");
		assert_eq!(done.pid(), OHCI_PID_SETUP);
		assert_eq!(done.delay_interrupt(), 1);
		done.complete(OHCI_CC_NO_ERROR, 0);
		assert!(done.succeeded());
		assert_eq!(done.remaining(), 0);

		// Out-of-range PID, delay and toggle are refused.
		assert_eq!(
			OhciTd::new(0x4000, 8, 3, 0, 0).err(),
			Some(UsbError::FieldOverflow)
		);
		assert_eq!(
			OhciTd::new(0x4000, 8, 0, 8, 0).err(),
			Some(UsbError::FieldOverflow)
		);
		assert_eq!(
			OhciTd::new(0x4000, 8, 0, 0, 4).err(),
			Some(UsbError::FieldOverflow)
		);
		// A buffer that would wrap past the 32-bit address space is refused.
		assert_eq!(
			OhciTd::new(0xFFFF_FFFC, 8, 0, 0, 0).err(),
			Some(UsbError::FieldOverflow)
		);
	}

	#[test]
	fn ohci_hcca_words_read_back() {
		let mut hcca = [0u8; OHCI_HCCA_SIZE];
		assert_eq!(OHCI_HCCA_SIZE, 0x100);
		assert_eq!(OHCI_HCCA_INTERRUPT_TABLE, 32);
		assert_eq!(OHCI_HCCA_DONE_HEAD, 0x84);
		assert_eq!(ohci_hcca_done_head(&hcca), 0);
		assert_eq!(ohci_hcca_frame_number(&hcca), 0);
		hcca[0x80] = 0x34;
		hcca[0x81] = 0x12;
		hcca[0x84] = 0x78;
		hcca[0x85] = 0x56;
		hcca[0x86] = 0x34;
		hcca[0x87] = 0x12;
		assert_eq!(ohci_hcca_frame_number(&hcca), 0x1234);
		assert_eq!(ohci_hcca_done_head(&hcca), 0x1234_5678);
		assert_eq!(ohci_interrupt_slot(0), 0);
		assert_eq!(ohci_interrupt_slot(31), 31);
		assert_eq!(ohci_interrupt_slot(32), 0);
		assert_eq!(ohci_interrupt_slot(65), 1);
	}
}


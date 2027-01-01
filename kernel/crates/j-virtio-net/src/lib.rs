//! J virtio-net protocol (`docs/j-kernel.md` parallel slice 4d).
//!
//! No_std, no-dependency and allocation-free over caller buffers:
//!
//! - [`VirtioNetHeader`]: the modern 12-byte and legacy 10-byte virtio-net
//!   packet headers (flags, gso_type, hdr_len, gso_size, csum_start,
//!   csum_offset, plus num_buffers on the modern header) with strict
//!   validation against the frame length.
//! - [`udp_checksum_offsets`] / [`udp_payload`]: compute `csum_start` and
//!   `csum_offset` for a UDP datagram inside an Ethernet+IPv4+UDP frame.
//! - Control virtqueue commands: `MAC_ADDR_SET` (class 0x01, command 0x01, a
//!   6-byte MAC) and the RX mode commands (class 0x01, commands 0x01-0x06, a
//!   bounded 0/1 value).
//! - Feature bits, a supported-subset check and the
//!   driver-offer/guest-accept negotiation helper.
//!
//! Every length, flag, offset and command is validated before use and a
//! malformed buffer answers a bounded [`VirtioNetError`] instead of panicking.
#![cfg_attr(not(test), no_std)]

/// Modern virtio-net header length in bytes (includes num_buffers).
pub const MODERN_HEADER_LEN: usize = 12;
/// Legacy virtio-net header length in bytes (no num_buffers).
pub const LEGACY_HEADER_LEN: usize = 10;

/// Header flag: checksum offload requested (NEEDS_CSUM).
pub const FLAG_NEEDS_CSUM: u8 = 0x01;
/// Header flag: host checksum valid (HOST_CSUM / DATA_VALID).
pub const FLAG_HOST_CSUM: u8 = 0x02;
/// Header flag: host checksum data valid.
pub const FLAG_HOST_CSUM_DATA_VALID: u8 = 0x04;
/// Header flag: host checksum data present.
pub const FLAG_HOST_CSUM_DATA: u8 = 0x08;
/// Header flag: segmentation offload enabled (GSO).
pub const FLAG_GSO: u8 = 0x10;
/// Header flag: GSO is UDP segmentation.
pub const FLAG_GSO_UDP: u8 = 0x20;
/// Mask of every header flag this crate knows.
pub const FLAG_MASK: u8 = FLAG_NEEDS_CSUM
	| FLAG_HOST_CSUM
	| FLAG_HOST_CSUM_DATA_VALID
	| FLAG_HOST_CSUM_DATA
	| FLAG_GSO
	| FLAG_GSO_UDP;

/// GSO type: none.
pub const GSO_NONE: u8 = 0;
/// GSO type: TCP over IPv4.
pub const GSO_TCPV4: u8 = 1;
/// GSO type: UDP.
pub const GSO_UDP: u8 = 3;
/// GSO type: TCP over IPv6.
pub const GSO_TCPV6: u8 = 4;
/// GSO type flag: ECN (OR'd into a GSO type).
pub const GSO_ECN: u8 = 0x80;
/// GSO type: UDP with ECN.
pub const GSO_UDP_ECN: u8 = GSO_UDP | GSO_ECN;

/// Control virtqueue class: MAC address.
pub const CTRL_CLASS_MAC: u8 = 0x01;
/// Control virtqueue command: set the MAC address.
pub const CTRL_MAC_ADDR_SET: u8 = 0x01;
/// Control virtqueue class: receive mode.
pub const CTRL_CLASS_RX: u8 = 0x00;
/// RX mode command: promiscuous.
pub const CTRL_RX_PROMISC: u8 = 0x01;
/// RX mode command: all multicast.
pub const CTRL_RX_ALLMULTI: u8 = 0x02;
/// RX mode command: all unicast.
pub const CTRL_RX_ALLUNI: u8 = 0x03;
/// RX mode command: no multicast.
pub const CTRL_RX_NOMULTI: u8 = 0x04;
/// RX mode command: no unicast.
pub const CTRL_RX_NOUNI: u8 = 0x05;
/// RX mode command: no broadcast.
pub const CTRL_RX_NOBCAST: u8 = 0x06;

/// Control command acknowledgement: success.
pub const CTRL_ACK_OK: u8 = 0;
/// Control command acknowledgement: error.
pub const CTRL_ACK_ERR: u8 = 1;

/// Feature bit: checksum offload.
pub const VIRTIO_NET_F_CSUM: u64 = 1 << 0;
/// Feature bit: guest handles checksums.
pub const VIRTIO_NET_F_GUEST_CSUM: u64 = 1 << 1;
/// Feature bit: guest offloads control.
pub const VIRTIO_NET_F_CTRL_GUEST_OFFLOADS: u64 = 1 << 2;
/// Feature bit: device has a MAC address.
pub const VIRTIO_NET_F_MAC: u64 = 1 << 5;
/// Feature bit: GSO.
pub const VIRTIO_NET_F_GSO: u64 = 1 << 6;
/// Feature bit: guest TSO over IPv4.
pub const VIRTIO_NET_F_GUEST_TSO4: u64 = 1 << 7;
/// Feature bit: guest TSO over IPv6.
pub const VIRTIO_NET_F_GUEST_TSO6: u64 = 1 << 8;
/// Feature bit: guest ECN.
pub const VIRTIO_NET_F_GUEST_ECN: u64 = 1 << 9;
/// Feature bit: guest UDP fragmentation offload.
pub const VIRTIO_NET_F_GUEST_UFO: u64 = 1 << 10;
/// Feature bit: host TSO over IPv4.
pub const VIRTIO_NET_F_HOST_TSO4: u64 = 1 << 11;
/// Feature bit: host TSO over IPv6.
pub const VIRTIO_NET_F_HOST_TSO6: u64 = 1 << 12;
/// Feature bit: host ECN.
pub const VIRTIO_NET_F_HOST_ECN: u64 = 1 << 13;
/// Feature bit: host UDP fragmentation offload.
pub const VIRTIO_NET_F_HOST_UFO: u64 = 1 << 14;
/// Feature bit: mergeable receive buffers.
pub const VIRTIO_NET_F_MRG_RXBUF: u64 = 1 << 15;
/// Feature bit: link status available.
pub const VIRTIO_NET_F_STATUS: u64 = 1 << 16;
/// Feature bit: control virtqueue.
pub const VIRTIO_NET_F_CTRL_VQ: u64 = 1 << 17;
/// Feature bit: receive mode control.
pub const VIRTIO_NET_F_CTRL_RX: u64 = 1 << 18;
/// Feature bit: VLAN control.
pub const VIRTIO_NET_F_CTRL_VLAN: u64 = 1 << 19;
/// Feature bit: guest announce.
pub const VIRTIO_NET_F_GUEST_ANNOUNCE: u64 = 1 << 21;
/// Feature bit: multiple queues.
pub const VIRTIO_NET_F_MQ: u64 = 1 << 22;
/// Feature bit: MAC address control.
pub const VIRTIO_NET_F_CTRL_MAC_ADDR: u64 = 1 << 23;

/// The feature bits this crate implements and accepts.
pub const SUPPORTED_FEATURES: u64 = VIRTIO_NET_F_MAC
	| VIRTIO_NET_F_STATUS
	| VIRTIO_NET_F_CSUM
	| VIRTIO_NET_F_GUEST_CSUM
	| VIRTIO_NET_F_GSO
	| VIRTIO_NET_F_MRG_RXBUF
	| VIRTIO_NET_F_CTRL_VQ
	| VIRTIO_NET_F_CTRL_RX
	| VIRTIO_NET_F_CTRL_MAC_ADDR;

/// Ethertype for ARP.
const ETHERTYPE_ARP: u16 = 0x0806;
/// Ethertype for IPv4.
const ETHERTYPE_IPV4: u16 = 0x0800;
/// Ethernet header length.
const ETH_HEADER_LEN: usize = 14;
/// IPv4 protocol number for UDP.
const IP_PROTO_UDP: u8 = 17;

/// Bounded virtio-net protocol error.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum VirtioNetError {
	/// A buffer is shorter than the structure it must hold.
	Truncated,
	/// A header flag bit is not one this crate knows.
	BadFlags,
	/// A GSO type is not NONE/TCPV4/UDP/TCPV6 (with the ECN bit).
	BadGsoType,
	/// A GSO type is set with a zero gso_size, or gso_size is set without one.
	BadGsoSize,
	/// A GSO or checksum header length is zero or shorter than the header.
	BadHeaderLen,
	/// The header's hdr_len runs past the frame.
	HeaderTooLong,
	/// A checksum offset pair lies outside the frame.
	CsumOutOfRange,
	/// A MAC address is zero or broadcast (not a real hardware address).
	BadMac,
	/// A control virtqueue class is unknown.
	UnknownCtrlClass,
	/// A control virtqueue command is unknown for its class.
	UnknownCtrlCommand,
	/// A control command carries a wrong number of bytes.
	BadCtrlLength,
	/// A control RX mode value is outside the bounded set (0 or 1).
	BadCtrlValue,
	/// A frame is not IPv4 over Ethernet.
	NotIpv4,
	/// An IPv4 header length is under 20 bytes or past the frame.
	BadIhl,
	/// An IPv4 packet is not UDP.
	NotUdp,
	/// A feature bit is not in the supported subset.
	UnsupportedFeature,
	/// The guest wanted a feature the device does not offer.
	FeatureNotOffered,
}

/// A decoded virtio-net packet header.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct VirtioNetHeader {
	/// Header flags (FLAG_* bits).
	pub flags: u8,
	/// GSO type (GSO_* value, possibly with the ECN bit).
	pub gso_type: u8,
	/// Length of the packet header (Ethernet + IP + transport) in bytes.
	pub hdr_len: u16,
	/// GSO segment size in bytes (always present in memory, zero for legacy).
	pub gso_size: u16,
	/// Start of the checksummed region, from the frame start.
	pub csum_start: u16,
	/// Offset of the checksum field from csum_start.
	pub csum_offset: u16,
	/// Number of receive buffers (modern header only; zero for legacy).
	pub num_buffers: u16,
}

impl VirtioNetHeader {
	/// A zeroed header (no offloads).
	pub fn none() -> VirtioNetHeader {
		VirtioNetHeader { flags: 0, gso_type: GSO_NONE, hdr_len: 0, gso_size: 0, csum_start: 0, csum_offset: 0, num_buffers: 0 }
	}

	/// Whether the header requests checksum offload.
	pub fn needs_csum(&self) -> bool {
		self.flags & FLAG_NEEDS_CSUM != 0
	}

	/// Whether the header carries a GSO (segmentation offload) type.
	pub fn is_gso(&self) -> bool {
		self.gso_type != GSO_NONE
	}

	/// Whether the GSO ECN bit is set.
	pub fn gso_ecn(&self) -> bool {
		self.gso_type & GSO_ECN != 0
	}

	/// The GSO type without the ECN bit.
	pub fn gso_base(&self) -> u8 {
		self.gso_type & !GSO_ECN
	}
}

fn le16(bytes: &[u8], at: usize) -> u16 {
	u16::from_le_bytes([ bytes[at], bytes[at + 1] ])
}

fn be16(bytes: &[u8], at: usize) -> u16 {
	u16::from_be_bytes([ bytes[at], bytes[at + 1] ])
}

/// Whether a GSO type byte is one of the known types (ECN bit allowed).
pub fn gso_type_valid(gso_type: u8) -> bool {
	let base = gso_type & !GSO_ECN;
	base == GSO_NONE || base == GSO_TCPV4 || base == GSO_UDP || base == GSO_TCPV6
}

/// Validate a header against its frame length.
///
/// Refuses unknown flag bits, an unknown GSO type, a GSO type with a zero
/// gso_size, a GSO flag with no GSO type, a GSO_UDP flag whose type is not
/// UDP, a hdr_len of zero when a GSO or checksum is requested, a hdr_len past
/// the frame, and checksum offsets outside the frame.
pub fn validate_header(header: &VirtioNetHeader, frame_len: usize) -> Result<(), VirtioNetError> {
	if header.flags & !FLAG_MASK != 0 {
		return Err(VirtioNetError::BadFlags);
	}
	if !gso_type_valid(header.gso_type) {
		return Err(VirtioNetError::BadGsoType);
	}
	let gso = header.gso_type != GSO_NONE;
	let gso_flag = header.flags & FLAG_GSO != 0;
	if gso_flag && !gso {
		return Err(VirtioNetError::BadGsoType);
	}
	if gso && !gso_flag {
		return Err(VirtioNetError::BadGsoType);
	}
	if header.flags & FLAG_GSO_UDP != 0 && header.gso_base() != GSO_UDP {
		return Err(VirtioNetError::BadGsoType);
	}
	if gso {
		if header.gso_size == 0 {
			return Err(VirtioNetError::BadGsoSize);
		}
		if header.hdr_len == 0 {
			return Err(VirtioNetError::BadHeaderLen);
		}
	}
	if header.hdr_len as usize > frame_len {
		return Err(VirtioNetError::HeaderTooLong);
	}
	if header.needs_csum() {
		if header.hdr_len == 0 {
			return Err(VirtioNetError::BadHeaderLen);
		}
		let start = header.csum_start as usize;
		let offset = header.csum_offset as usize;
		// The checksum field is two bytes; both it and the start must sit
		// inside the frame.
		if start >= frame_len || offset > frame_len || start + offset + 2 > frame_len {
			return Err(VirtioNetError::CsumOutOfRange);
		}
	}
	Ok(())
}

/// Encode a modern 12-byte virtio-net header into `out`.
pub fn encode_modern(header: &VirtioNetHeader, out: &mut [u8]) -> Result<usize, VirtioNetError> {
	if out.len() < MODERN_HEADER_LEN {
		return Err(VirtioNetError::Truncated);
	}
	if header.flags & !FLAG_MASK != 0 {
		return Err(VirtioNetError::BadFlags);
	}
	if !gso_type_valid(header.gso_type) {
		return Err(VirtioNetError::BadGsoType);
	}
	out[0] = header.flags;
	out[1] = header.gso_type;
	out[2..4].copy_from_slice(&header.hdr_len.to_le_bytes());
	out[4..6].copy_from_slice(&header.gso_size.to_le_bytes());
	out[6..8].copy_from_slice(&header.csum_start.to_le_bytes());
	out[8..10].copy_from_slice(&header.csum_offset.to_le_bytes());
	out[10..12].copy_from_slice(&header.num_buffers.to_le_bytes());
	Ok(MODERN_HEADER_LEN)
}

/// Decode a modern 12-byte virtio-net header.
pub fn decode_modern(bytes: &[u8]) -> Result<VirtioNetHeader, VirtioNetError> {
	if bytes.len() < MODERN_HEADER_LEN {
		return Err(VirtioNetError::Truncated);
	}
	let header = VirtioNetHeader {
		flags: bytes[0],
		gso_type: bytes[1],
		hdr_len: le16(bytes, 2),
		gso_size: le16(bytes, 4),
		csum_start: le16(bytes, 6),
		csum_offset: le16(bytes, 8),
		num_buffers: le16(bytes, 10),
	};
	if header.flags & !FLAG_MASK != 0 {
		return Err(VirtioNetError::BadFlags);
	}
	if !gso_type_valid(header.gso_type) {
		return Err(VirtioNetError::BadGsoType);
	}
	Ok(header)
}

/// Encode a legacy 10-byte virtio-net header into `out` (num_buffers dropped).
pub fn encode_legacy(header: &VirtioNetHeader, out: &mut [u8]) -> Result<usize, VirtioNetError> {
	if out.len() < LEGACY_HEADER_LEN {
		return Err(VirtioNetError::Truncated);
	}
	if header.flags & !FLAG_MASK != 0 {
		return Err(VirtioNetError::BadFlags);
	}
	if !gso_type_valid(header.gso_type) {
		return Err(VirtioNetError::BadGsoType);
	}
	out[0] = header.flags;
	out[1] = header.gso_type;
	out[2..4].copy_from_slice(&header.hdr_len.to_le_bytes());
	out[4..6].copy_from_slice(&header.gso_size.to_le_bytes());
	out[6..8].copy_from_slice(&header.csum_start.to_le_bytes());
	out[8..10].copy_from_slice(&header.csum_offset.to_le_bytes());
	Ok(LEGACY_HEADER_LEN)
}

/// Decode a legacy 10-byte virtio-net header (num_buffers reads as zero).
pub fn decode_legacy(bytes: &[u8]) -> Result<VirtioNetHeader, VirtioNetError> {
	if bytes.len() < LEGACY_HEADER_LEN {
		return Err(VirtioNetError::Truncated);
	}
	let header = VirtioNetHeader {
		flags: bytes[0],
		gso_type: bytes[1],
		hdr_len: le16(bytes, 2),
		gso_size: le16(bytes, 4),
		csum_start: le16(bytes, 6),
		csum_offset: le16(bytes, 8),
		num_buffers: 0,
	};
	if header.flags & !FLAG_MASK != 0 {
		return Err(VirtioNetError::BadFlags);
	}
	if !gso_type_valid(header.gso_type) {
		return Err(VirtioNetError::BadGsoType);
	}
	Ok(header)
}

/// The byte offset of the IPv4 header inside an Ethernet+IPv4 frame, and its
/// length, validated against the frame.
fn ipv4_slice(frame: &[u8]) -> Result<(usize, usize), VirtioNetError> {
	if frame.len() < ETH_HEADER_LEN + 20 {
		return Err(VirtioNetError::Truncated);
	}
	if be16(frame, 12) != ETHERTYPE_IPV4 {
		if be16(frame, 12) == ETHERTYPE_ARP {
			return Err(VirtioNetError::NotIpv4);
		}
		return Err(VirtioNetError::NotIpv4);
	}
	let ihl = (frame[ETH_HEADER_LEN] & 0x0f) as usize;
	if (frame[ETH_HEADER_LEN] >> 4) != 4 || ihl < 5 {
		return Err(VirtioNetError::BadIhl);
	}
	let ip_len = ihl * 4;
	if ETH_HEADER_LEN + ip_len > frame.len() {
		return Err(VirtioNetError::BadIhl);
	}
	Ok((ETH_HEADER_LEN, ip_len))
}

/// The UDP header start offset (the virtio `csum_start`) and checksum field
/// offset (the virtio `csum_offset`, always 6 for UDP) for an
/// Ethernet+IPv4+UDP frame.
pub fn udp_checksum_offsets(frame: &[u8]) -> Result<(u16, u16), VirtioNetError> {
	let (ip_start, ip_len) = ipv4_slice(frame)?;
	if frame[ip_start + 9] != IP_PROTO_UDP {
		return Err(VirtioNetError::NotUdp);
	}
	let udp_start = ip_start + ip_len;
	if udp_start + 8 > frame.len() {
		return Err(VirtioNetError::Truncated);
	}
	let udp_len = be16(frame, udp_start + 4) as usize;
	if udp_len < 8 || udp_start + udp_len > frame.len() {
		return Err(VirtioNetError::Truncated);
	}
	Ok((udp_start as u16, 6))
}

/// The UDP payload offset and length inside an Ethernet+IPv4+UDP frame, from
/// the IPv4 header's total length bounded by the frame.
pub fn udp_payload(frame: &[u8]) -> Result<(usize, usize), VirtioNetError> {
	let (ip_start, ip_len) = ipv4_slice(frame)?;
	if frame[ip_start + 9] != IP_PROTO_UDP {
		return Err(VirtioNetError::NotUdp);
	}
	let total = be16(frame, ip_start + 2) as usize;
	if total < ip_len + 8 || ip_start + total > frame.len() {
		return Err(VirtioNetError::Truncated);
	}
	let udp_start = ip_start + ip_len;
	let udp_len = be16(frame, udp_start + 4) as usize;
	if udp_len < 8 || udp_start + udp_len > ip_start + total {
		return Err(VirtioNetError::Truncated);
	}
	Ok((udp_start + 8, udp_len - 8))
}

/// Build a virtio-net header for a UDP checksum offload inside `frame`.
pub fn udp_offload_header(frame: &[u8]) -> Result<VirtioNetHeader, VirtioNetError> {
	let (csum_start, csum_offset) = udp_checksum_offsets(frame)?;
	let (ip_start, ip_len) = ipv4_slice(frame)?;
	let hdr_len = csum_start as usize + 8;
	if hdr_len > frame.len() {
		return Err(VirtioNetError::Truncated);
	}
	let mut header = VirtioNetHeader::none();
	header.flags = FLAG_NEEDS_CSUM;
	header.hdr_len = hdr_len as u16;
	header.csum_start = csum_start;
	header.csum_offset = csum_offset;
	let _ = (ip_start, ip_len);
	validate_header(&header, frame.len())?;
	Ok(header)
}

/// A control virtqueue command.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum CtrlCommand {
	/// Set the device MAC address.
	MacAddrSet {
		/// The 6-byte MAC address.
		mac: [u8; 6],
	},
	/// Set one receive-mode control command (0 or 1).
	RxMode {
		/// One of the `CTRL_RX_*` commands.
		command: u8,
		/// The bounded value (0 or 1).
		value: u16,
	},
}

/// Whether an RX mode command number is in the bounded set.
pub fn rx_command_valid(command: u8) -> bool {
	command >= CTRL_RX_PROMISC && command <= CTRL_RX_NOBCAST
}

/// Encode `VIRTIO_NET_CTRL_MAC_ADDR_SET` into `out` (8 bytes: class, command,
/// MAC).
pub fn encode_ctrl_mac_set(mac: &[u8; 6], out: &mut [u8]) -> Result<usize, VirtioNetError> {
	if out.len() < 8 {
		return Err(VirtioNetError::Truncated);
	}
	let mut zero = true;
	let mut broadcast = true;
	let mut i = 0;
	while i < 6 {
		if mac[i] != 0 {
			zero = false;
		}
		if mac[i] != 0xff {
			broadcast = false;
		}
		i += 1;
	}
	if zero || broadcast {
		return Err(VirtioNetError::BadMac);
	}
	out[0] = CTRL_CLASS_MAC;
	out[1] = CTRL_MAC_ADDR_SET;
	out[2..8].copy_from_slice(mac);
	Ok(8)
}

/// Encode an RX mode control command (4 bytes: class, command, value LE16).
pub fn encode_ctrl_rx(command: u8, value: u16, out: &mut [u8]) -> Result<usize, VirtioNetError> {
	if out.len() < 4 {
		return Err(VirtioNetError::Truncated);
	}
	if !rx_command_valid(command) {
		return Err(VirtioNetError::UnknownCtrlCommand);
	}
	if value > 1 {
		return Err(VirtioNetError::BadCtrlValue);
	}
	out[0] = CTRL_CLASS_RX;
	out[1] = command;
	out[2..4].copy_from_slice(&value.to_le_bytes());
	Ok(4)
}

/// Decode one control virtqueue command from `bytes` (class, command, data).
pub fn decode_ctrl_command(bytes: &[u8]) -> Result<CtrlCommand, VirtioNetError> {
	if bytes.len() < 2 {
		return Err(VirtioNetError::Truncated);
	}
	let class = bytes[0];
	let command = bytes[1];
	if class != CTRL_CLASS_MAC && class != CTRL_CLASS_RX {
		return Err(VirtioNetError::UnknownCtrlClass);
	}
	if class == CTRL_CLASS_RX {
		if !rx_command_valid(command) {
			return Err(VirtioNetError::UnknownCtrlCommand);
		}
		if bytes.len() < 4 {
			return Err(VirtioNetError::BadCtrlLength);
		}
		let value = le16(bytes, 2);
		if value > 1 {
			return Err(VirtioNetError::BadCtrlValue);
		}
		return Ok(CtrlCommand::RxMode { command, value });
	}
	// class MAC: only MAC_ADDR_SET is known.
	if command != CTRL_MAC_ADDR_SET {
		return Err(VirtioNetError::UnknownCtrlCommand);
	}
	if bytes.len() < 8 {
		return Err(VirtioNetError::BadCtrlLength);
	}
	let mut mac = [0u8; 6];
	mac.copy_from_slice(&bytes[2..8]);
	let mut zero = true;
	let mut broadcast = true;
	let mut i = 0;
	while i < 6 {
		if mac[i] != 0 {
			zero = false;
		}
		if mac[i] != 0xff {
			broadcast = false;
		}
		i += 1;
	}
	if zero || broadcast {
		return Err(VirtioNetError::BadMac);
	}
	Ok(CtrlCommand::MacAddrSet { mac })
}

/// Whether a feature mask is inside the supported subset.
pub fn validate_features(mask: u64) -> Result<(), VirtioNetError> {
	if mask & !SUPPORTED_FEATURES != 0 {
		return Err(VirtioNetError::UnsupportedFeature);
	}
	Ok(())
}

/// Negotiate features: the driver offers `wanted` and accepts the intersection
/// with the device's `device` features, refusing a bit the device does not
/// offer or this crate does not support.
pub fn negotiate_features(device: u64, wanted: u64) -> Result<u64, VirtioNetError> {
	if wanted & !SUPPORTED_FEATURES != 0 {
		return Err(VirtioNetError::UnsupportedFeature);
	}
	if wanted & !device != 0 {
		return Err(VirtioNetError::FeatureNotOffered);
	}
	Ok(wanted & device & SUPPORTED_FEATURES)
}

#[cfg(test)]
mod tests {
	use super::*;

	fn build_udp_frame(payload: &[u8]) -> Vec<u8> {
		let udp_len = 8 + payload.len();
		let ip_total = 20 + udp_len;
		let mut frame = Vec::new();
		// Ethernet: dst broadcast, src 02:00:00:00:00:01, ethertype IPv4.
		frame.extend_from_slice(&[ 0xff, 0xff, 0xff, 0xff, 0xff, 0xff ]);
		frame.extend_from_slice(&[ 0x02, 0, 0, 0, 0, 0x01 ]);
		frame.extend_from_slice(&ETHERTYPE_IPV4.to_be_bytes());
		// IPv4: version 4, IHL 5, proto UDP, total length.
		frame.push(0x45);
		frame.push(0);
		frame.extend_from_slice(&(ip_total as u16).to_be_bytes());
		frame.extend_from_slice(&[ 0, 0, 0, 0 ]);
		frame.push(64);
		frame.push(IP_PROTO_UDP);
		frame.extend_from_slice(&[ 0, 0 ]);
		frame.extend_from_slice(&[ 192, 168, 1, 10 ]);
		frame.extend_from_slice(&[ 192, 168, 1, 20 ]);
		// UDP: src port, dst port, length, checksum 0 (offload), payload.
		frame.extend_from_slice(&5000u16.to_be_bytes());
		frame.extend_from_slice(&6000u16.to_be_bytes());
		frame.extend_from_slice(&(udp_len as u16).to_be_bytes());
		frame.extend_from_slice(&[ 0, 0 ]);
		frame.extend_from_slice(payload);
		frame
	}

	#[test]
	fn modern_header_round_trip_and_validate() {
		let mut header = VirtioNetHeader::none();
		header.flags = FLAG_NEEDS_CSUM;
		header.hdr_len = 42;
		header.csum_start = 34;
		header.csum_offset = 6;
		header.num_buffers = 3;
		let mut buf = [0u8; MODERN_HEADER_LEN];
		let written = encode_modern(&header, &mut buf).expect("modern header encodes");
		assert_eq!(written, MODERN_HEADER_LEN);
		let back = decode_modern(&buf).expect("modern header decodes");
		assert_eq!(back, header);
		assert!(back.needs_csum());
		assert!(!back.is_gso());
		assert_eq!(back.num_buffers, 3);
		validate_header(&back, 60).expect("header validates inside a 60-byte frame");

		// A GSO header with ECN type round-trips too.
		let mut gso = VirtioNetHeader::none();
		gso.flags = FLAG_GSO | FLAG_GSO_UDP;
		gso.gso_type = GSO_UDP_ECN;
		gso.hdr_len = 42;
		gso.gso_size = 1400;
		let mut gbuf = [0u8; MODERN_HEADER_LEN];
		encode_modern(&gso, &mut gbuf).expect("gso encodes");
		let gback = decode_modern(&gbuf).expect("gso decodes");
		assert_eq!(gback, gso);
		assert!(gback.is_gso());
		assert!(gback.gso_ecn());
		assert_eq!(gback.gso_base(), GSO_UDP);
		validate_header(&gback, 1500).expect("gso validates");
	}

	#[test]
	fn legacy_header_round_trip_and_validate() {
		let mut header = VirtioNetHeader::none();
		header.flags = FLAG_NEEDS_CSUM;
		header.hdr_len = 42;
		header.csum_start = 34;
		header.csum_offset = 6;
		let mut buf = [0u8; LEGACY_HEADER_LEN];
		let written = encode_legacy(&header, &mut buf).expect("legacy header encodes");
		assert_eq!(written, LEGACY_HEADER_LEN);
		let back = decode_legacy(&buf).expect("legacy header decodes");
		assert_eq!(back, header);
		assert_eq!(back.num_buffers, 0);
		validate_header(&back, 60).expect("legacy header validates");
		// The modern decoder also reads the 10 legacy bytes plus a zero tail.
		let mut padded = [0u8; MODERN_HEADER_LEN];
		padded[..LEGACY_HEADER_LEN].copy_from_slice(&buf);
		assert_eq!(decode_modern(&padded).expect("padded decodes"), header);
	}

	#[test]
	fn header_refusals() {
		let good = VirtioNetHeader::none();

		// Truncated buffers.
		assert_eq!(decode_modern(&[0u8; 8]), Err(VirtioNetError::Truncated));
		assert_eq!(decode_legacy(&[0u8; 8]), Err(VirtioNetError::Truncated));
		assert_eq!(encode_modern(&good, &mut [0u8; 4]), Err(VirtioNetError::Truncated));
		assert_eq!(encode_legacy(&good, &mut [0u8; 4]), Err(VirtioNetError::Truncated));

		// Unknown flag bit.
		let mut bad_flags = good;
		bad_flags.flags = 0x80;
		assert_eq!(validate_header(&bad_flags, 100), Err(VirtioNetError::BadFlags));
		assert_eq!(encode_modern(&bad_flags, &mut [0u8; MODERN_HEADER_LEN]), Err(VirtioNetError::BadFlags));
		let mut raw = [0u8; MODERN_HEADER_LEN];
		raw[0] = 0x80;
		assert_eq!(decode_modern(&raw), Err(VirtioNetError::BadFlags));

		// Unknown GSO type.
		let mut bad_gso = good;
		bad_gso.gso_type = 2;
		assert_eq!(validate_header(&bad_gso, 100), Err(VirtioNetError::BadGsoType));
		let mut raw2 = [0u8; MODERN_HEADER_LEN];
		raw2[1] = 2;
		assert_eq!(decode_modern(&raw2), Err(VirtioNetError::BadGsoType));

		// GSO flag without a GSO type, and a GSO type without the flag.
		let mut flag_only = good;
		flag_only.flags = FLAG_GSO;
		assert_eq!(validate_header(&flag_only, 100), Err(VirtioNetError::BadGsoType));
		let mut type_only = good;
		type_only.gso_type = GSO_TCPV4;
		assert_eq!(validate_header(&type_only, 100), Err(VirtioNetError::BadGsoType));

		// GSO_UDP flag with a TCP type.
		let mut wrong_udp = good;
		wrong_udp.flags = FLAG_GSO | FLAG_GSO_UDP;
		wrong_udp.gso_type = GSO_TCPV4;
		wrong_udp.hdr_len = 42;
		wrong_udp.gso_size = 1400;
		assert_eq!(validate_header(&wrong_udp, 1500), Err(VirtioNetError::BadGsoType));

		// GSO with zero gso_size and zero hdr_len.
		let mut zero_size = good;
		zero_size.flags = FLAG_GSO;
		zero_size.gso_type = GSO_TCPV4;
		zero_size.hdr_len = 42;
		zero_size.gso_size = 0;
		assert_eq!(validate_header(&zero_size, 1500), Err(VirtioNetError::BadGsoSize));
		let mut zero_hdr = good;
		zero_hdr.flags = FLAG_GSO;
		zero_hdr.gso_type = GSO_TCPV4;
		zero_hdr.gso_size = 1400;
		assert_eq!(validate_header(&zero_hdr, 1500), Err(VirtioNetError::BadHeaderLen));

		// hdr_len past the frame.
		let mut long_hdr = good;
		long_hdr.hdr_len = 500;
		assert_eq!(validate_header(&long_hdr, 100), Err(VirtioNetError::HeaderTooLong));

		// Checksum offsets outside the frame.
		let mut csum = good;
		csum.flags = FLAG_NEEDS_CSUM;
		csum.hdr_len = 42;
		csum.csum_start = 34;
		csum.csum_offset = 6;
		assert_eq!(validate_header(&csum, 40), Err(VirtioNetError::HeaderTooLong));
	}

	#[test]
	fn csum_offsets_outside_the_frame_are_refused() {
		let mut header = VirtioNetHeader::none();
		header.flags = FLAG_NEEDS_CSUM;
		header.hdr_len = 42;
		header.csum_start = 200;
		header.csum_offset = 6;
		assert_eq!(validate_header(&header, 60), Err(VirtioNetError::CsumOutOfRange));
		header.csum_start = 50;
		header.csum_offset = 20;
		assert_eq!(validate_header(&header, 60), Err(VirtioNetError::CsumOutOfRange));
		header.hdr_len = 0;
		header.csum_start = 34;
		header.csum_offset = 6;
		assert_eq!(validate_header(&header, 60), Err(VirtioNetError::BadHeaderLen));
	}

	#[test]
	fn udp_csum_offsets_inside_eth_ipv4_udp_frame() {
		let frame = build_udp_frame(b"hello udp");
		let (start, offset) = udp_checksum_offsets(&frame).expect("UDP offsets");
		assert_eq!(start, 34); // 14 Ethernet + 20 IPv4
		assert_eq!(offset, 6); // UDP checksum field
		let (payload_off, payload_len) = udp_payload(&frame).expect("UDP payload");
		assert_eq!(payload_off, 42); // 14 + 20 + 8
		assert_eq!(payload_len, 9);
		assert_eq!(&frame[payload_off..payload_off + payload_len], b"hello udp");

		let header = udp_offload_header(&frame).expect("offload header");
		assert!(header.needs_csum());
		assert_eq!(header.hdr_len, 42);
		assert_eq!(header.csum_start, 34);
		assert_eq!(header.csum_offset, 6);
		validate_header(&header, frame.len()).expect("offload header validates");
		let mut buf = [0u8; MODERN_HEADER_LEN];
		encode_modern(&header, &mut buf).expect("encodes");
		assert_eq!(decode_modern(&buf).expect("decodes"), header);

		// Options: an IPv4 header with IHL 6 (24 bytes) moves the start by 4.
		let mut opts = build_udp_frame(b"abc");
		opts[14] = 0x46;
		// Insert 4 option bytes after the 20-byte IPv4 header.
		for _ in 0..4 {
			opts.insert(34, 0);
		}
		let (start2, offset2) = udp_checksum_offsets(&opts).expect("options offsets");
		assert_eq!(start2, 38);
		assert_eq!(offset2, 6);
	}

	#[test]
	fn udp_helper_refusals() {
		let frame = build_udp_frame(b"x");
		// Wrong ethertype.
		let mut bad_eth = frame.clone();
		bad_eth[12..14].copy_from_slice(&ETHERTYPE_ARP.to_be_bytes());
		assert_eq!(udp_checksum_offsets(&bad_eth), Err(VirtioNetError::NotIpv4));
		// Not version 4 / IHL too small.
		let mut bad_ihl = frame.clone();
		bad_ihl[14] = 0x44;
		assert_eq!(udp_checksum_offsets(&bad_ihl), Err(VirtioNetError::BadIhl));
		let mut bad_ver = frame.clone();
		bad_ver[14] = 0x65;
		assert_eq!(udp_checksum_offsets(&bad_ver), Err(VirtioNetError::BadIhl));
		// Not UDP.
		let mut tcp = frame.clone();
		tcp[14 + 9] = 6;
		assert_eq!(udp_checksum_offsets(&tcp), Err(VirtioNetError::NotUdp));
		assert_eq!(udp_payload(&tcp), Err(VirtioNetError::NotUdp));
		// Truncated frame, bad UDP length, IP total past the frame.
		assert_eq!(udp_checksum_offsets(&frame[..20]), Err(VirtioNetError::Truncated));
		let mut short_udp = frame.clone();
		let ulen = short_udp.len() - 34;
		short_udp[34 + 4..34 + 6].copy_from_slice(&((ulen - 2) as u16).to_be_bytes());
		assert_eq!(udp_checksum_offsets(&short_udp), Err(VirtioNetError::Truncated));
		let mut bad_total = frame.clone();
		bad_total[14 + 2..14 + 4].copy_from_slice(&500u16.to_be_bytes());
		assert_eq!(udp_payload(&bad_total), Err(VirtioNetError::Truncated));
	}

	#[test]
	fn control_mac_set_round_trip_and_refusals() {
		let mac = [ 0x02, 0x11, 0x22, 0x33, 0x44, 0x55 ];
		let mut buf = [0u8; 8];
		let written = encode_ctrl_mac_set(&mac, &mut buf).expect("MAC set encodes");
		assert_eq!(written, 8);
		assert_eq!(buf[0], CTRL_CLASS_MAC);
		assert_eq!(buf[1], CTRL_MAC_ADDR_SET);
		let decoded = decode_ctrl_command(&buf).expect("MAC set decodes");
		assert_eq!(decoded, CtrlCommand::MacAddrSet { mac });

		// Refusals: zero and broadcast MAC, short encode/decode buffer, unknown command.
		assert_eq!(encode_ctrl_mac_set(&[0u8; 6], &mut buf), Err(VirtioNetError::BadMac));
		assert_eq!(encode_ctrl_mac_set(&[0xffu8; 6], &mut buf), Err(VirtioNetError::BadMac));
		assert_eq!(encode_ctrl_mac_set(&mac, &mut [0u8; 4]), Err(VirtioNetError::Truncated));
		let mut zero_mac = buf;
		zero_mac[2..8].copy_from_slice(&[0u8; 6]);
		assert_eq!(decode_ctrl_command(&zero_mac), Err(VirtioNetError::BadMac));
		assert_eq!(decode_ctrl_command(&[0x01, 0x01, 0x02, 0x00]), Err(VirtioNetError::BadCtrlLength));
		assert_eq!(decode_ctrl_command(&[0x01, 0x09, 0x02, 0x00]), Err(VirtioNetError::UnknownCtrlCommand));
		assert_eq!(decode_ctrl_command(&[CTRL_CLASS_RX, 0x09, 0x01, 0x00]), Err(VirtioNetError::UnknownCtrlCommand));
		assert_eq!(decode_ctrl_command(&[CTRL_CLASS_RX, CTRL_RX_PROMISC, 0x02, 0x00]), Err(VirtioNetError::BadCtrlValue));
		assert_eq!(decode_ctrl_command(&[0x09, 0x01]), Err(VirtioNetError::UnknownCtrlClass));
		assert_eq!(decode_ctrl_command(&[0x01]), Err(VirtioNetError::Truncated));
	}

	#[test]
	fn control_rx_mode_round_trip_and_refusals() {
		let mut buf = [0u8; 4];
		for command in CTRL_RX_PROMISC..=CTRL_RX_NOBCAST {
			for value in 0..=1u16 {
				let written = encode_ctrl_rx(command, value, &mut buf).expect("RX mode encodes");
				assert_eq!(written, 4);
				assert_eq!(buf[0], CTRL_CLASS_RX);
				assert_eq!(buf[1], command);
				let decoded = decode_ctrl_command(&buf).expect("RX mode decodes");
				assert_eq!(decoded, CtrlCommand::RxMode { command, value });
			}
		}
		// The bounded mask: 0/1 only.
		assert_eq!(encode_ctrl_rx(CTRL_RX_PROMISC, 2, &mut buf), Err(VirtioNetError::BadCtrlValue));
		assert_eq!(encode_ctrl_rx(0x09, 1, &mut buf), Err(VirtioNetError::UnknownCtrlCommand));
		assert_eq!(encode_ctrl_rx(CTRL_RX_NOUNI, 1, &mut [0u8; 2]), Err(VirtioNetError::Truncated));
		let mut bad_mask = [0u8; 4];
		bad_mask[0] = CTRL_CLASS_RX;
		bad_mask[1] = CTRL_RX_NOUNI;
		bad_mask[2] = 7;
		assert_eq!(decode_ctrl_command(&bad_mask), Err(VirtioNetError::BadCtrlValue));
		assert_eq!(decode_ctrl_command(&[CTRL_CLASS_RX, CTRL_RX_NOUNI]), Err(VirtioNetError::BadCtrlLength));
	}

	#[test]
	fn feature_validation_and_negotiation() {
		validate_features(VIRTIO_NET_F_MAC | VIRTIO_NET_F_STATUS | VIRTIO_NET_F_CTRL_VQ).expect("supported subset");
		assert_eq!(validate_features(1 << 40), Err(VirtioNetError::UnsupportedFeature));

		// The driver accepts only wanted bits the device offers.
		let device = VIRTIO_NET_F_MAC | VIRTIO_NET_F_STATUS | VIRTIO_NET_F_CTRL_VQ | VIRTIO_NET_F_MQ;
		let wanted = VIRTIO_NET_F_MAC | VIRTIO_NET_F_CTRL_VQ;
		let accepted = negotiate_features(device, wanted).expect("negotiates");
		assert_eq!(accepted, VIRTIO_NET_F_MAC | VIRTIO_NET_F_CTRL_VQ);
		validate_features(accepted).expect("accepted set is supported");

		// Wanted but not offered is refused.
		let wanted_extra = VIRTIO_NET_F_MAC | VIRTIO_NET_F_GSO;
		assert_eq!(negotiate_features(device, wanted_extra), Err(VirtioNetError::FeatureNotOffered));
		// Wanted but not supported by this crate is refused.
		assert_eq!(
			negotiate_features(device | VIRTIO_NET_F_MQ, VIRTIO_NET_F_MQ),
			Err(VirtioNetError::UnsupportedFeature)
		);
	}
}

//! J real-NIC + DHCP driver model (`docs/j-kernel.md` Slice 8, job 00001460).
//!
//! The host-testable Ethernet NIC and DHCP client over a [`NicTransport`]
//! seam: the e1000-style control/status and RX/TX ring registers, the 16-byte
//! legacy RX/TX descriptors and a bounded descriptor ring, and a DHCP client
//! that frames DISCOVER/REQUEST as broadcast UDP 68->67 through `j-net`,
//! handles OFFER/ACK/NAK, and applies the lease to a `j-route` [`RouteTable`].
//! No_std, allocation-free and no MMIO: the kernel's HAL supplies the real
//! transport and host tests use [`MockNic`].
#![cfg_attr(not(test), no_std)]

use j_net::{build_udp_frame, parse_udp_frame, NetError, ETH_HEADER_LEN, IPV4_HEADER_LEN, UDP_HEADER_LEN};
use j_route::{Ipv4Addr, RouteError, RouteTable};

/// Legacy RX/TX descriptor size in bytes.
pub const DESC_SIZE: usize = 16;
/// Smallest descriptor ring depth (entries).
pub const RING_MIN_DEPTH: u16 = 8;
/// Largest descriptor ring depth (entries).
pub const RING_MAX_DEPTH: u16 = 256;

/// NIC control register (e1000-style offsets).
pub const NIC_CTRL: u32 = 0x0000;
/// NIC status register.
pub const NIC_STATUS: u32 = 0x0008;
/// NIC interrupt mask set.
pub const NIC_IMS: u32 = 0x00D0;
/// Receive control register.
pub const NIC_RCTL: u32 = 0x0100;
/// Transmit control register.
pub const NIC_TCTL: u32 = 0x0400;
/// RX descriptor ring base low.
pub const NIC_RDBAL: u32 = 0x2800;
/// RX descriptor ring base high.
pub const NIC_RDBAH: u32 = 0x2804;
/// RX descriptor ring length in bytes.
pub const NIC_RDLEN: u32 = 0x2808;
/// RX descriptor ring head.
pub const NIC_RDH: u32 = 0x2810;
/// RX descriptor ring tail.
pub const NIC_RDT: u32 = 0x2818;
/// TX descriptor ring base low.
pub const NIC_TDBAL: u32 = 0x3800;
/// TX descriptor ring base high.
pub const NIC_TDBAH: u32 = 0x3804;
/// TX descriptor ring length in bytes.
pub const NIC_TDLEN: u32 = 0x3808;
/// TX descriptor ring head.
pub const NIC_TDH: u32 = 0x3810;
/// TX descriptor ring tail.
pub const NIC_TDT: u32 = 0x3818;
/// Receive address low (MAC bytes 0..4).
pub const NIC_RAL: u32 = 0x5400;
/// Receive address high (MAC bytes 4..6 plus the AV bit).
pub const NIC_RAH: u32 = 0x5404;

/// CTRL: set link up (SLU) and auto-speed detection (ASDE).
pub const CTRL_SLU: u32 = 1 << 6;
/// CTRL: auto-speed detection enable.
pub const CTRL_ASDE: u32 = 1 << 5;
/// STATUS: link up.
pub const STATUS_LU: u32 = 1 << 1;
/// RCTL: receive enable.
pub const RCTL_EN: u32 = 1 << 1;
/// RCTL: broadcast accept mode.
pub const RCTL_BAM: u32 = 1 << 15;
/// RCTL: strip Ethernet CRC.
pub const RCTL_SECRC: u32 = 1 << 26;
/// TCTL: transmit enable.
pub const TCTL_EN: u32 = 1 << 1;
/// TCTL: pad short packets.
pub const TCTL_PSP: u32 = 1 << 3;
/// TCTL collision threshold (0x10) and collision distance (0x40) values.
pub const TCTL_CT: u32 = 0x10 << 4;
/// TCTL collision distance.
pub const TCTL_COLD: u32 = 0x40 << 12;
/// RAH: address valid.
pub const RAH_AV: u32 = 1 << 31;

/// RX descriptor status: descriptor done.
pub const RX_STATUS_DD: u8 = 0x01;
/// RX descriptor status: end of packet.
pub const RX_STATUS_EOP: u8 = 0x02;
/// RX descriptor error: CRC error.
pub const RX_ERROR_CRC: u8 = 1 << 1;
/// RX descriptor error: sequence error.
pub const RX_ERROR_SEQ: u8 = 1 << 2;
/// TX descriptor command: end of packet.
pub const TX_CMD_EOP: u8 = 0x01;
/// TX descriptor command: insert FCS/CRC.
pub const TX_CMD_IFCS: u8 = 0x02;
/// TX descriptor command: report status (write back DD).
pub const TX_CMD_RS: u8 = 0x08;
/// TX descriptor status: descriptor done.
pub const TX_STATUS_DD: u8 = 0x01;

/// BOOTP fixed header length.
pub const BOOTP_HEADER_LEN: usize = 236;
/// DHCP magic cookie.
pub const DHCP_MAGIC: [u8; 4] = [0x63, 0x82, 0x53, 0x63];
/// DHCP client port (UDP).
pub const DHCP_CLIENT_PORT: u16 = 68;
/// DHCP server port (UDP).
pub const DHCP_SERVER_PORT: u16 = 67;
/// BOOTP op: request.
pub const DHCP_OP_REQUEST: u8 = 1;
/// BOOTP op: reply.
pub const DHCP_OP_REPLY: u8 = 2;
/// DHCP message type: DISCOVER.
pub const DHCP_MSG_DISCOVER: u8 = 1;
/// DHCP message type: OFFER.
pub const DHCP_MSG_OFFER: u8 = 2;
/// DHCP message type: REQUEST.
pub const DHCP_MSG_REQUEST: u8 = 3;
/// DHCP message type: ACK.
pub const DHCP_MSG_ACK: u8 = 5;
/// DHCP message type: NAK.
pub const DHCP_MSG_NAK: u8 = 6;
/// DHCP option: subnet mask.
pub const OPT_SUBNET_MASK: u8 = 1;
/// DHCP option: router.
pub const OPT_ROUTER: u8 = 3;
/// DHCP option: DNS server.
pub const OPT_DNS: u8 = 6;
/// DHCP option: requested IP address.
pub const OPT_REQUESTED_IP: u8 = 50;
/// DHCP option: lease time in seconds.
pub const OPT_LEASE_TIME: u8 = 51;
/// DHCP option: message type.
pub const OPT_MESSAGE_TYPE: u8 = 53;
/// DHCP option: server identifier.
pub const OPT_SERVER_ID: u8 = 54;
/// DHCP option: parameter request list.
pub const OPT_PARAM_REQUEST: u8 = 55;
/// DHCP option: end marker.
pub const OPT_END: u8 = 255;
/// Largest DHCP payload this model handles.
pub const DHCP_PAYLOAD_MAX: usize = 548;
/// Largest Ethernet frame the model handles.
pub const FRAME_MAX: usize = 1514;
/// DHCP exchange poll budget.
pub const MAX_DHCP_POLLS: usize = 8;
/// Largest frame the mock NIC buffers for the client.
pub const MOCK_FRAME_MAX: usize = 640;

/// Why a NIC/DHCP call failed.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum NicError {
	/// The ring depth is not a power of two in 8..=256.
	BadQueueSize,
	/// The ring the caller names is full.
	RingFull,
	/// The ring has no completed descriptor.
	RingEmpty,
	/// The caller's buffer is too small.
	BufferTooSmall,
	/// The link is down.
	LinkDown,
	/// The packet was malformed or carried an unexpected value.
	BadPacket,
	/// No reply arrived within the poll budget.
	NoReply,
	/// The codec refused the frame.
	Net(NetError),
	/// The route table refused the interface or gateway.
	Route(RouteError),
}

impl From<NetError> for NicError {
	fn from(error: NetError) -> NicError {
		NicError::Net(error)
	}
}

impl From<RouteError> for NicError {
	fn from(error: RouteError) -> NicError {
		NicError::Route(error)
	}
}

impl NicError {
	/// Stable short code for kernel log lines and tests.
	pub fn code(self) -> &'static str {
		match self {
			NicError::BadQueueSize => "JNIC_BAD_QUEUE_SIZE",
			NicError::RingFull => "JNIC_RING_FULL",
			NicError::RingEmpty => "JNIC_RING_EMPTY",
			NicError::BufferTooSmall => "JNIC_BUFFER_TOO_SMALL",
			NicError::LinkDown => "JNIC_LINK_DOWN",
			NicError::BadPacket => "JNIC_BAD_PACKET",
			NicError::NoReply => "JNIC_NO_REPLY",
			NicError::Net(_) => "JNIC_NET",
			NicError::Route(_) => "JNIC_ROUTE",
		}
	}
}

fn put_u16(buf: &mut [u8], offset: usize, value: u16) {
	buf[offset..offset + 2].copy_from_slice(&value.to_le_bytes());
}

fn get_u16(buf: &[u8], offset: usize) -> u16 {
	u16::from_le_bytes([buf[offset], buf[offset + 1]])
}

fn put_be16(buf: &mut [u8], offset: usize, value: u16) {
	buf[offset..offset + 2].copy_from_slice(&value.to_be_bytes());
}

fn put_be32(buf: &mut [u8], offset: usize, value: u32) {
	buf[offset..offset + 4].copy_from_slice(&value.to_be_bytes());
}

fn get_be32(buf: &[u8], offset: usize) -> u32 {
	u32::from_be_bytes([buf[offset], buf[offset + 1], buf[offset + 2], buf[offset + 3]])
}

/// CTRL register value that brings the link up with auto-speed detection.
pub fn ctrl_enable() -> u32 {
	CTRL_SLU | CTRL_ASDE
}

/// True when STATUS reports the link up.
pub fn status_link_up(status: u32) -> bool {
	status & STATUS_LU != 0
}

/// RCTL register value: receive enabled, broadcast accepted, CRC stripped.
pub fn rctl_enable() -> u32 {
	RCTL_EN | RCTL_BAM | RCTL_SECRC
}

/// TCTL register value: transmit enabled, short packets padded, standard
/// collision threshold and distance.
pub fn tctl_enable() -> u32 {
	TCTL_EN | TCTL_PSP | TCTL_CT | TCTL_COLD
}

/// The RAL/RAH pair for `mac`.
pub fn mac_registers(mac: [u8; 6]) -> (u32, u32) {
	let ral = u32::from_le_bytes([mac[0], mac[1], mac[2], mac[3]]);
	let rah = (mac[4] as u32) | ((mac[5] as u32) << 8) | RAH_AV;
	(ral, rah)
}

/// The MAC address from RAL/RAH.
pub fn parse_mac(ral: u32, rah: u32) -> [u8; 6] {
	let low = ral.to_le_bytes();
	[low[0], low[1], low[2], low[3], (rah & 0xFF) as u8, ((rah >> 8) & 0xFF) as u8]
}

/// Byte length of a descriptor ring of `depth` entries.
pub fn ring_length_bytes(depth: u16) -> Result<u32, NicError> {
	if depth < RING_MIN_DEPTH || depth > RING_MAX_DEPTH || !depth.is_power_of_two() {
		return Err(NicError::BadQueueSize);
	}
	Ok(depth as u32 * DESC_SIZE as u32)
}

/// A bounded descriptor ring (16-byte descriptors, one slot kept empty).
#[derive(Clone, Copy, Debug)]
pub struct DescRing {
	depth: u16,
	head: u16,
	tail: u16,
	used: u16,
}

impl DescRing {
	/// Build a ring of `depth` entries (a power of two in 8..=256).
	pub fn new(depth: u16) -> Result<DescRing, NicError> {
		ring_length_bytes(depth)?;
		Ok(DescRing {
			depth,
			head: 0,
			tail: 0,
			used: 0,
		})
	}

	/// Ring depth in entries.
	pub fn depth(&self) -> u16 {
		self.depth
	}

	/// Consumer index.
	pub fn head(&self) -> u16 {
		self.head
	}

	/// Producer index.
	pub fn tail(&self) -> u16 {
		self.tail
	}

	/// Entries handed to the device and not yet completed.
	pub fn in_flight(&self) -> u16 {
		self.used
	}

	/// Hand a descriptor slot to the device: returns the slot index and
	/// advances the tail; refuses when the ring is full.
	pub fn push(&mut self) -> Result<u16, NicError> {
		let next = (self.tail + 1) % self.depth;
		if next == self.head {
			return Err(NicError::RingFull);
		}
		let slot = self.tail;
		self.tail = next;
		self.used += 1;
		Ok(slot)
	}

	/// Complete the oldest descriptor: returns the slot index and advances the
	/// head; refuses when nothing is in flight.
	pub fn complete(&mut self) -> Result<u16, NicError> {
		if self.used == 0 {
			return Err(NicError::RingEmpty);
		}
		let slot = self.head;
		self.head = (self.head + 1) % self.depth;
		self.used -= 1;
		Ok(slot)
	}
}

/// A legacy 16-byte receive descriptor.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct RxDesc {
	/// Buffer address.
	pub addr: u64,
	/// Received frame length.
	pub length: u16,
	/// Packet checksum.
	pub checksum: u16,
	/// Status bits (DD, EOP).
	pub status: u8,
	/// Error bits.
	pub errors: u8,
	/// Special field.
	pub special: u16,
}

impl RxDesc {
	/// An empty descriptor pointing at `addr`.
	pub fn new(addr: u64) -> RxDesc {
		RxDesc {
			addr,
			length: 0,
			checksum: 0,
			status: 0,
			errors: 0,
			special: 0,
		}
	}

	/// True when the device marked the descriptor done.
	pub fn done(&self) -> bool {
		self.status & RX_STATUS_DD != 0
	}

	/// Encode the 16-byte descriptor.
	pub fn encode(&self) -> [u8; DESC_SIZE] {
		let mut out = [0u8; DESC_SIZE];
		out[0..8].copy_from_slice(&self.addr.to_le_bytes());
		put_u16(&mut out, 8, self.length);
		put_u16(&mut out, 10, self.checksum);
		out[12] = self.status;
		out[13] = self.errors;
		put_u16(&mut out, 14, self.special);
		out
	}

	/// Decode a 16-byte descriptor.
	pub fn decode(buf: &[u8; DESC_SIZE]) -> RxDesc {
		RxDesc {
			addr: u64::from_le_bytes([
				buf[0], buf[1], buf[2], buf[3], buf[4], buf[5], buf[6], buf[7],
			]),
			length: get_u16(buf, 8),
			checksum: get_u16(buf, 10),
			status: buf[12],
			errors: buf[13],
			special: get_u16(buf, 14),
		}
	}
}

/// A legacy 16-byte transmit descriptor.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct TxDesc {
	/// Buffer address.
	pub addr: u64,
	/// Frame length.
	pub length: u16,
	/// Command bits (EOP, IFCS, RS).
	pub cmd: u8,
	/// Status bits (DD).
	pub status: u8,
}

impl TxDesc {
	/// A descriptor for a whole frame at `addr`, ready to send with status
	/// reporting.
	pub fn new(addr: u64, length: u16) -> TxDesc {
		TxDesc {
			addr,
			length,
			cmd: TX_CMD_EOP | TX_CMD_IFCS | TX_CMD_RS,
			status: 0,
		}
	}

	/// True when the device marked the descriptor done.
	pub fn done(&self) -> bool {
		self.status & TX_STATUS_DD != 0
	}

	/// Encode the 16-byte descriptor.
	pub fn encode(&self) -> [u8; DESC_SIZE] {
		let mut out = [0u8; DESC_SIZE];
		out[0..8].copy_from_slice(&self.addr.to_le_bytes());
		put_u16(&mut out, 8, self.length);
		out[11] = self.cmd;
		out[12] = self.status;
		out
	}

	/// Decode a 16-byte descriptor.
	pub fn decode(buf: &[u8; DESC_SIZE]) -> TxDesc {
		TxDesc {
			addr: u64::from_le_bytes([
				buf[0], buf[1], buf[2], buf[3], buf[4], buf[5], buf[6], buf[7],
			]),
			length: get_u16(buf, 8),
			cmd: buf[11],
			status: buf[12],
		}
	}
}

/// A parsed DHCP message.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct DhcpMessage {
	/// BOOTP op (1 request, 2 reply).
	pub op: u8,
	/// Transaction id.
	pub xid: u32,
	/// Client address.
	pub ciaddr: [u8; 4],
	/// Your (offered/assigned) address.
	pub yiaddr: [u8; 4],
	/// Client hardware address.
	pub chaddr: [u8; 6],
	/// Message type (option 53).
	pub msg_type: u8,
	/// Server identifier (option 54), zero when absent.
	pub server_id: [u8; 4],
	/// Subnet mask (option 1) and presence.
	pub subnet_mask: [u8; 4],
	/// Whether option 1 was present.
	pub has_mask: bool,
	/// Router (option 3) and presence.
	pub router: [u8; 4],
	/// Whether option 3 was present.
	pub has_router: bool,
	/// Lease seconds (option 51) and presence.
	pub lease_time: u32,
	/// Whether option 51 was present.
	pub has_lease: bool,
	/// Requested IP (option 50), zero when absent.
	pub requested_ip: [u8; 4],
}

const EMPTY_DHCP: DhcpMessage = DhcpMessage {
	op: 0,
	xid: 0,
	ciaddr: [0; 4],
	yiaddr: [0; 4],
	chaddr: [0; 6],
	msg_type: 0,
	server_id: [0; 4],
	subnet_mask: [0; 4],
	has_mask: false,
	router: [0; 4],
	has_router: false,
	lease_time: 0,
	has_lease: false,
	requested_ip: [0; 4],
};

fn push_option(out: &mut [u8], pos: &mut usize, code: u8, data: &[u8]) -> Result<(), NicError> {
	let need = 2 + data.len();
	if *pos + need > out.len() {
		return Err(NicError::BufferTooSmall);
	}
	out[*pos] = code;
	out[*pos + 1] = data.len() as u8;
	out[*pos + 2..*pos + need].copy_from_slice(data);
	*pos += need;
	Ok(())
}

/// Build a DHCP client message (DISCOVER, or REQUEST with the offered address
/// and server id) into `out`, returning its length.
pub fn build_dhcp_packet(
	out: &mut [u8],
	msg_type: u8,
	xid: u32,
	ciaddr: [u8; 4],
	chaddr: [u8; 6],
	requested_ip: Option<[u8; 4]>,
	server_id: Option<[u8; 4]>,
) -> Result<usize, NicError> {
	if out.len() < BOOTP_HEADER_LEN + 4 + 24 {
		return Err(NicError::BufferTooSmall);
	}
	for byte in out[..BOOTP_HEADER_LEN + 4].iter_mut() {
		*byte = 0;
	}
	out[0] = DHCP_OP_REQUEST;
	out[1] = 1;
	out[2] = 6;
	put_be32(out, 4, xid);
	put_be16(out, 10, 0x8000);
	out[12..16].copy_from_slice(&ciaddr);
	out[28..34].copy_from_slice(&chaddr);
	out[236..240].copy_from_slice(&DHCP_MAGIC);
	let mut pos = 240;
	push_option(out, &mut pos, OPT_MESSAGE_TYPE, &[msg_type])?;
	push_option(out, &mut pos, OPT_PARAM_REQUEST, &[OPT_SUBNET_MASK, OPT_ROUTER, OPT_DNS])?;
	if let Some(ip) = requested_ip {
		push_option(out, &mut pos, OPT_REQUESTED_IP, &ip)?;
	}
	if let Some(server) = server_id {
		push_option(out, &mut pos, OPT_SERVER_ID, &server)?;
	}
	if pos >= out.len() {
		return Err(NicError::BufferTooSmall);
	}
	out[pos] = OPT_END;
	pos += 1;
	Ok(pos)
}

/// Build a DHCP server reply (OFFER/ACK/NAK) into `out`, returning its length.
#[allow(clippy::too_many_arguments)]
pub fn build_dhcp_reply(
	out: &mut [u8],
	msg_type: u8,
	xid: u32,
	yiaddr: [u8; 4],
	chaddr: [u8; 6],
	server_id: [u8; 4],
	subnet_mask: [u8; 4],
	router: [u8; 4],
	lease_seconds: u32,
) -> Result<usize, NicError> {
	if out.len() < BOOTP_HEADER_LEN + 4 + 48 {
		return Err(NicError::BufferTooSmall);
	}
	for byte in out[..BOOTP_HEADER_LEN + 4].iter_mut() {
		*byte = 0;
	}
	out[0] = DHCP_OP_REPLY;
	out[1] = 1;
	out[2] = 6;
	put_be32(out, 4, xid);
	out[16..20].copy_from_slice(&yiaddr);
	out[20..24].copy_from_slice(&server_id);
	out[28..34].copy_from_slice(&chaddr);
	out[236..240].copy_from_slice(&DHCP_MAGIC);
	let mut pos = 240;
	push_option(out, &mut pos, OPT_MESSAGE_TYPE, &[msg_type])?;
	push_option(out, &mut pos, OPT_SERVER_ID, &server_id)?;
	if msg_type != DHCP_MSG_NAK {
		push_option(out, &mut pos, OPT_SUBNET_MASK, &subnet_mask)?;
		push_option(out, &mut pos, OPT_ROUTER, &router)?;
		push_option(out, &mut pos, OPT_LEASE_TIME, &lease_seconds.to_be_bytes())?;
	}
	if pos >= out.len() {
		return Err(NicError::BufferTooSmall);
	}
	out[pos] = OPT_END;
	pos += 1;
	Ok(pos)
}

fn parse_dhcp(payload: &[u8], reply: bool) -> Result<DhcpMessage, NicError> {
	if payload.len() < BOOTP_HEADER_LEN + 4 {
		return Err(NicError::BadPacket);
	}
	let want_op = if reply { DHCP_OP_REPLY } else { DHCP_OP_REQUEST };
	if payload[0] != want_op || payload[1] != 1 || payload[2] != 6 {
		return Err(NicError::BadPacket);
	}
	if payload[236..240] != DHCP_MAGIC {
		return Err(NicError::BadPacket);
	}
	let mut message = EMPTY_DHCP;
	message.op = payload[0];
	message.xid = get_be32(payload, 4);
	message.ciaddr.copy_from_slice(&payload[12..16]);
	message.yiaddr.copy_from_slice(&payload[16..20]);
	message.chaddr.copy_from_slice(&payload[28..34]);
	let mut pos = 240;
	let mut has_type = false;
	while pos < payload.len() {
		let code = payload[pos];
		pos += 1;
		if code == 0 {
			continue;
		}
		if code == OPT_END {
			break;
		}
		if pos >= payload.len() {
			return Err(NicError::BadPacket);
		}
		let len = payload[pos] as usize;
		pos += 1;
		let end = pos.checked_add(len).ok_or(NicError::BadPacket)?;
		if end > payload.len() {
			return Err(NicError::BadPacket);
		}
		let value = &payload[pos..end];
		match code {
			OPT_MESSAGE_TYPE => {
				if len < 1 {
					return Err(NicError::BadPacket);
				}
				message.msg_type = value[0];
				has_type = true;
			}
			OPT_SUBNET_MASK => {
				if len >= 4 {
					message.subnet_mask.copy_from_slice(&value[..4]);
					message.has_mask = true;
				}
			}
			OPT_ROUTER => {
				if len >= 4 {
					message.router.copy_from_slice(&value[..4]);
					message.has_router = true;
				}
			}
			OPT_LEASE_TIME => {
				if len >= 4 {
					message.lease_time = get_be32(value, 0);
					message.has_lease = true;
				}
			}
			OPT_SERVER_ID => {
				if len >= 4 {
					message.server_id.copy_from_slice(&value[..4]);
				}
			}
			OPT_REQUESTED_IP => {
				if len >= 4 {
					message.requested_ip.copy_from_slice(&value[..4]);
				}
			}
			_ => {}
		}
		pos = end;
	}
	if !has_type {
		return Err(NicError::BadPacket);
	}
	Ok(message)
}

/// Parse a DHCP server reply (op must be 2).
pub fn parse_dhcp_packet(payload: &[u8]) -> Result<DhcpMessage, NicError> {
	parse_dhcp(payload, true)
}

/// Parse a DHCP client request (op must be 1).
pub fn parse_dhcp_request(payload: &[u8]) -> Result<DhcpMessage, NicError> {
	parse_dhcp(payload, false)
}

/// The transport a NIC driver plugs in behind: a real MMIO/DMA transport in
/// the kernel, [`MockNic`] in host tests.
pub trait NicTransport {
	/// The interface MAC address.
	fn mac(&self) -> [u8; 6];
	/// Whether the link is up.
	fn link_up(&self) -> bool;
	/// Transmit one Ethernet frame.
	fn transmit(&mut self, frame: &[u8]) -> Result<(), NicError>;
	/// Receive one Ethernet frame into `out`, or `None` when none is pending.
	fn receive(&mut self, out: &mut [u8]) -> Result<Option<usize>, NicError>;
}

/// A DHCP lease.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct DhcpLease {
	/// Assigned IPv4 address.
	pub ip: [u8; 4],
	/// Subnet mask.
	pub subnet_mask: [u8; 4],
	/// Default gateway.
	pub router: [u8; 4],
	/// DHCP server identifier.
	pub server_id: [u8; 4],
	/// Lease duration in seconds.
	pub lease_seconds: u32,
}

/// The client's DHCP state.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum DhcpState {
	/// Nothing started.
	Init,
	/// DISCOVER sent, waiting for an OFFER.
	Selecting,
	/// REQUEST sent, waiting for an ACK.
	Requesting,
	/// Lease acquired.
	Bound,
	/// The exchange was refused or malformed.
	Failed,
}

/// The DHCP client state machine.
#[derive(Clone, Copy, Debug)]
pub struct DhcpClient {
	mac: [u8; 6],
	xid: u32,
	state: DhcpState,
	offered_ip: [u8; 4],
	offered_server: [u8; 4],
	offered_mask: [u8; 4],
	offered_router: [u8; 4],
	offered_lease: u32,
	lease: Option<DhcpLease>,
}

impl DhcpClient {
	/// A client for `mac` with transaction id `xid`.
	pub fn new(mac: [u8; 6], xid: u32) -> DhcpClient {
		DhcpClient {
			mac,
			xid,
			state: DhcpState::Init,
			offered_ip: [0; 4],
			offered_server: [0; 4],
			offered_mask: [0; 4],
			offered_router: [0; 4],
			offered_lease: 0,
			lease: None,
		}
	}

	/// The current state.
	pub fn state(&self) -> DhcpState {
		self.state
	}

	/// The bound lease, if any.
	pub fn lease(&self) -> Option<DhcpLease> {
		self.lease
	}

	/// Start the exchange: send a broadcast DISCOVER.
	pub fn start<T: NicTransport>(&mut self, nic: &mut T) -> Result<DhcpState, NicError> {
		if !nic.link_up() {
			return Err(NicError::LinkDown);
		}
		if nic.mac() != self.mac {
			return Err(NicError::BadPacket);
		}
		self.lease = None;
		self.state = DhcpState::Selecting;
		self.send(nic, DHCP_MSG_DISCOVER, None, None)?;
		Ok(self.state)
	}

	fn send<T: NicTransport>(
		&mut self,
		nic: &mut T,
		msg_type: u8,
		requested: Option<[u8; 4]>,
		server: Option<[u8; 4]>,
	) -> Result<(), NicError> {
		let mut payload = [0u8; DHCP_PAYLOAD_MAX];
		let payload_len = build_dhcp_packet(&mut payload, msg_type, self.xid, [0; 4], self.mac, requested, server)?;
		let mut frame = [0u8; ETH_HEADER_LEN + IPV4_HEADER_LEN + UDP_HEADER_LEN + DHCP_PAYLOAD_MAX];
		let frame_len = build_udp_frame(
			&mut frame,
			[0xff; 6],
			self.mac,
			[0; 4],
			[255; 4],
			DHCP_CLIENT_PORT,
			DHCP_SERVER_PORT,
			&payload[..payload_len],
		)?;
		nic.transmit(&frame[..frame_len])
	}

	/// Take one pending reply frame, if any, and advance the exchange.
	pub fn poll<T: NicTransport>(&mut self, nic: &mut T) -> Result<DhcpState, NicError> {
		let mut frame = [0u8; FRAME_MAX];
		let Some(len) = nic.receive(&mut frame)? else {
			return Ok(self.state);
		};
		if len > frame.len() {
			return Err(NicError::BufferTooSmall);
		}
		self.on_frame(nic, &frame[..len])?;
		Ok(self.state)
	}

	fn on_frame<T: NicTransport>(&mut self, nic: &mut T, frame: &[u8]) -> Result<(), NicError> {
		let udp = parse_udp_frame(frame)?;
		if udp.src_port != DHCP_SERVER_PORT || udp.dst_port != DHCP_CLIENT_PORT {
			return Ok(());
		}
		let reply = parse_dhcp_packet(udp.payload)?;
		if reply.xid != self.xid || reply.chaddr != self.mac {
			return Ok(());
		}
		match (self.state, reply.msg_type) {
			(DhcpState::Selecting, DHCP_MSG_OFFER) => {
				if reply.yiaddr == [0; 4] || reply.server_id == [0; 4] || !reply.has_mask || !reply.has_router {
					self.state = DhcpState::Failed;
					return Ok(());
				}
				self.offered_ip = reply.yiaddr;
				self.offered_server = reply.server_id;
				self.offered_mask = reply.subnet_mask;
				self.offered_router = reply.router;
				self.offered_lease = reply.lease_time;
				self.state = DhcpState::Requesting;
				self.send(nic, DHCP_MSG_REQUEST, Some(self.offered_ip), Some(self.offered_server))?;
			}
			(DhcpState::Requesting, DHCP_MSG_ACK) => {
				if reply.yiaddr != self.offered_ip {
					self.state = DhcpState::Failed;
					return Ok(());
				}
				self.lease = Some(DhcpLease {
					ip: reply.yiaddr,
					subnet_mask: if reply.has_mask { reply.subnet_mask } else { self.offered_mask },
					router: if reply.has_router { reply.router } else { self.offered_router },
					server_id: if reply.server_id != [0; 4] { reply.server_id } else { self.offered_server },
					lease_seconds: if reply.has_lease { reply.lease_time } else { self.offered_lease },
				});
				self.state = DhcpState::Bound;
			}
			(DhcpState::Requesting, DHCP_MSG_NAK) => {
				self.state = DhcpState::Failed;
			}
			_ => {}
		}
		Ok(())
	}

	/// Run DISCOVER -> OFFER -> REQUEST -> ACK within the poll budget.
	pub fn acquire<T: NicTransport>(&mut self, nic: &mut T) -> Result<DhcpLease, NicError> {
		self.start(nic)?;
		for _ in 0..MAX_DHCP_POLLS {
			let state = self.poll(nic)?;
			if state == DhcpState::Bound {
				if let Some(lease) = self.lease {
					return Ok(lease);
				}
			}
			if state == DhcpState::Failed {
				return Err(NicError::NoReply);
			}
		}
		Err(NicError::NoReply)
	}
}

/// Prefix length from a contiguous subnet mask; a non-contiguous mask is
/// refused.
pub fn prefix_from_mask(mask: [u8; 4]) -> Result<u8, NicError> {
	let value = u32::from_be_bytes(mask);
	if value == 0 {
		return Ok(0);
	}
	let ones = value.leading_ones() as u8;
	if ones < 32 && (value << ones) != 0 {
		return Err(NicError::BadPacket);
	}
	Ok(ones)
}

/// Apply a DHCP lease to a route table: add the interface with the mask's
/// prefix length and set the gateway when the lease names one.
pub fn apply_lease(lease: &DhcpLease, table: &mut RouteTable) -> Result<usize, NicError> {
	if lease.ip == [0; 4] {
		return Err(NicError::BadPacket);
	}
	let prefix = prefix_from_mask(lease.subnet_mask)?;
	let index = table.add_interface(Ipv4Addr::new(lease.ip), prefix, 1500)?;
	if lease.router != [0; 4] {
		table.set_gateway(Ipv4Addr::new(lease.router), index)?;
	}
	Ok(index)
}

/// A RAM-backed mock NIC + DHCP server for host tests: real Ethernet/IPv4/UDP
/// frames in both directions, one pending reply frame.
pub struct MockNic {
	mac: [u8; 6],
	link: bool,
	silent: bool,
	nak: bool,
	server_ip: [u8; 4],
	offer_ip: [u8; 4],
	mask: [u8; 4],
	router: [u8; 4],
	lease_seconds: u32,
	rx_frame: [u8; MOCK_FRAME_MAX],
	rx_len: usize,
	tx_count: u32,
	rx_count: u32,
	last_tx_len: usize,
	last_tx: [u8; FRAME_MAX],
}

impl MockNic {
	/// A mock NIC with the QEMU user-mode style lease 10.0.2.15/24 via server
	/// and router 10.0.2.2.
	pub fn new(mac: [u8; 6]) -> MockNic {
		MockNic {
			mac,
			link: true,
			silent: false,
			nak: false,
			server_ip: [10, 0, 2, 2],
			offer_ip: [10, 0, 2, 15],
			mask: [255, 255, 255, 0],
			router: [10, 0, 2, 2],
			lease_seconds: 86_400,
			rx_frame: [0u8; MOCK_FRAME_MAX],
			rx_len: 0,
			tx_count: 0,
			rx_count: 0,
			last_tx_len: 0,
			last_tx: [0u8; FRAME_MAX],
		}
	}

	/// Override the lease this mock offers.
	pub fn with_lease(
		mut self,
		offer_ip: [u8; 4],
		server_ip: [u8; 4],
		mask: [u8; 4],
		router: [u8; 4],
		lease_seconds: u32,
	) -> MockNic {
		self.offer_ip = offer_ip;
		self.server_ip = server_ip;
		self.mask = mask;
		self.router = router;
		self.lease_seconds = lease_seconds;
		self
	}

	/// Set the link state.
	pub fn set_link_up(&mut self, link: bool) {
		self.link = link;
	}

	/// Make the mock ignore requests (a unreachable server).
	pub fn set_silent(&mut self, silent: bool) {
		self.silent = silent;
	}

	/// Answer REQUESTs with NAK.
	pub fn set_nak(&mut self, nak: bool) {
		self.nak = nak;
	}

	/// Frames transmitted by the client.
	pub fn tx_count(&self) -> u32 {
		self.tx_count
	}

	/// Reply frames received by the client.
	pub fn rx_count(&self) -> u32 {
		self.rx_count
	}

	/// Length of the last transmitted frame.
	pub fn last_tx_len(&self) -> usize {
		self.last_tx_len
	}

	/// The last transmitted frame bytes.
	pub fn last_tx(&self) -> &[u8] {
		&self.last_tx[..self.last_tx_len]
	}

	/// Whether a reply frame is pending.
	pub fn rx_pending(&self) -> bool {
		self.rx_len > 0
	}
}

impl NicTransport for MockNic {
	fn mac(&self) -> [u8; 6] {
		self.mac
	}

	fn link_up(&self) -> bool {
		self.link
	}

	fn transmit(&mut self, frame: &[u8]) -> Result<(), NicError> {
		self.tx_count = self.tx_count.saturating_add(1);
		if frame.len() > self.last_tx.len() {
			return Err(NicError::BufferTooSmall);
		}
		self.last_tx_len = frame.len();
		self.last_tx[..frame.len()].copy_from_slice(frame);
		if self.silent {
			return Ok(());
		}
		let udp = parse_udp_frame(frame)?;
		if udp.src_port != DHCP_CLIENT_PORT || udp.dst_port != DHCP_SERVER_PORT {
			return Ok(());
		}
		let request = parse_dhcp_request(udp.payload)?;
		if request.chaddr != self.mac {
			return Ok(());
		}
		let reply_type = match request.msg_type {
			DHCP_MSG_DISCOVER => DHCP_MSG_OFFER,
			DHCP_MSG_REQUEST => {
				if self.nak {
					DHCP_MSG_NAK
				}
				else if request.requested_ip == self.offer_ip && request.server_id == self.server_ip {
					DHCP_MSG_ACK
				}
				else {
					DHCP_MSG_NAK
				}
			}
			_ => return Ok(()),
		};
		let yiaddr = if reply_type == DHCP_MSG_NAK { [0; 4] } else { self.offer_ip };
		let mut payload = [0u8; 320];
		let payload_len = build_dhcp_reply(
			&mut payload,
			reply_type,
			request.xid,
			yiaddr,
			request.chaddr,
			self.server_ip,
			self.mask,
			self.router,
			self.lease_seconds,
		)?;
		let mut reply = [0u8; MOCK_FRAME_MAX];
		let len = build_udp_frame(
			&mut reply,
			request.chaddr,
			self.mac,
			self.server_ip,
			[255; 4],
			DHCP_SERVER_PORT,
			DHCP_CLIENT_PORT,
			&payload[..payload_len],
		)?;
		if len > reply.len() {
			return Err(NicError::BufferTooSmall);
		}
		self.rx_frame[..len].copy_from_slice(&reply[..len]);
		self.rx_len = len;
		Ok(())
	}

	fn receive(&mut self, out: &mut [u8]) -> Result<Option<usize>, NicError> {
		if self.rx_len == 0 {
			return Ok(None);
		}
		if out.len() < self.rx_len {
			return Err(NicError::BufferTooSmall);
		}
		out[..self.rx_len].copy_from_slice(&self.rx_frame[..self.rx_len]);
		let len = self.rx_len;
		self.rx_len = 0;
		self.rx_count = self.rx_count.saturating_add(1);
		Ok(Some(len))
	}
}

#[cfg(test)]
mod tests {
	use super::*;

	const MAC: [u8; 6] = [0x52, 0x54, 0x00, 0x12, 0x34, 0x56];
	const XID: u32 = 0x1234_5678;

	#[test]
	fn register_offsets_and_enable_values() {
		assert_eq!(NIC_CTRL, 0x0000);
		assert_eq!(NIC_RCTL, 0x0100);
		assert_eq!(NIC_TCTL, 0x0400);
		assert_eq!(NIC_RDBAL, 0x2800);
		assert_eq!(NIC_TDT, 0x3818);
		assert_eq!(NIC_RAL, 0x5400);
		assert_eq!(ctrl_enable(), CTRL_SLU | CTRL_ASDE);
		assert!(status_link_up(STATUS_LU | 0x2));
		assert!(!status_link_up(0));
		assert_eq!(rctl_enable(), RCTL_EN | RCTL_BAM | RCTL_SECRC);
		assert_eq!(tctl_enable(), TCTL_EN | TCTL_PSP | TCTL_CT | TCTL_COLD);
		let (ral, rah) = mac_registers(MAC);
		assert_eq!(ral, u32::from_le_bytes([0x52, 0x54, 0x00, 0x12]));
		assert_eq!(rah, 0x34 | (0x56 << 8) | RAH_AV);
		assert_eq!(parse_mac(ral, rah), MAC);
	}

	#[test]
	fn descriptor_ring_and_descriptors() {
		assert_eq!(ring_length_bytes(8), Ok(128));
		assert_eq!(ring_length_bytes(256), Ok(4096));
		assert_eq!(ring_length_bytes(4), Err(NicError::BadQueueSize));
		assert_eq!(ring_length_bytes(48), Err(NicError::BadQueueSize));
		let mut ring = DescRing::new(8).expect("ring");
		assert_eq!(ring.depth(), 8);
		assert_eq!(ring.complete(), Err(NicError::RingEmpty));
		for i in 0..7 {
			assert_eq!(ring.push(), Ok(i));
		}
		assert_eq!(ring.push(), Err(NicError::RingFull));
		assert_eq!(ring.in_flight(), 7);
		assert_eq!(ring.complete(), Ok(0));
		assert_eq!(ring.complete(), Ok(1));
		assert_eq!(ring.head(), 2);
		assert_eq!(ring.push(), Ok(7));
		assert_eq!(ring.tail(), 0);
		assert_eq!(ring.in_flight(), 6);
		// Wrap the head and tail fully.
		for _ in 0..6 {
			ring.complete().expect("complete");
		}
		assert_eq!(ring.head(), 0);
		assert_eq!(ring.complete(), Err(NicError::RingEmpty));
		// Fully drain, then wrap the tail without a full refusal.
		let mut small = DescRing::new(8).expect("ring");
		for _ in 0..3 {
			small.push().expect("push");
			small.complete().expect("complete");
		}
		for _ in 0..7 {
			small.push().expect("push");
		}
		assert_eq!(small.push(), Err(NicError::RingFull));
		let rx = RxDesc {
			addr: 0x0000_0001_0000_1000,
			length: 128,
			checksum: 0,
			status: RX_STATUS_DD | RX_STATUS_EOP,
			errors: 0,
			special: 0,
		};
		assert!(rx.done());
		assert_eq!(RxDesc::decode(&rx.encode()), rx);
		let mut raw = rx.encode();
		raw[13] = RX_ERROR_CRC | RX_ERROR_SEQ;
		assert_eq!(RxDesc::decode(&raw).errors, RX_ERROR_CRC | RX_ERROR_SEQ);
		let tx = TxDesc::new(0x2000, 60);
		assert_eq!(tx.cmd, TX_CMD_EOP | TX_CMD_IFCS | TX_CMD_RS);
		assert!(!tx.done());
		assert_eq!(TxDesc::decode(&tx.encode()), tx);
		let done = TxDesc {
			status: TX_STATUS_DD,
			..tx
		};
		assert!(done.done());
		assert_eq!(TxDesc::decode(&done.encode()), done);
	}

	#[test]
	fn dhcp_packet_builds_discover_and_request_and_parses_reply() {
		let mut buf = [0u8; DHCP_PAYLOAD_MAX];
		let n = build_dhcp_packet(&mut buf, DHCP_MSG_DISCOVER, XID, [0; 4], MAC, None, None).expect("discover");
		assert_eq!(buf[0], DHCP_OP_REQUEST);
		assert_eq!(buf[1], 1);
		assert_eq!(buf[2], 6);
		assert_eq!(get_be32(&buf, 4), XID);
		assert_eq!(u16::from_be_bytes([buf[10], buf[11]]), 0x8000);
		assert_eq!(&buf[28..34], &MAC);
		assert_eq!(buf[236..240], DHCP_MAGIC);
		let request = parse_dhcp_request(&buf[..n]).expect("parse request");
		assert_eq!(request.msg_type, DHCP_MSG_DISCOVER);
		assert_eq!(request.xid, XID);
		assert_eq!(request.chaddr, MAC);
		assert_eq!(request.requested_ip, [0; 4]);
		// REQUEST carries the offered address and server id.
		let n = build_dhcp_packet(
			&mut buf,
			DHCP_MSG_REQUEST,
			XID,
			[0; 4],
			MAC,
			Some([10, 0, 2, 15]),
			Some([10, 0, 2, 2]),
		)
		.expect("request");
		let parsed = parse_dhcp_request(&buf[..n]).expect("parse");
		assert_eq!(parsed.msg_type, DHCP_MSG_REQUEST);
		assert_eq!(parsed.requested_ip, [10, 0, 2, 15]);
		assert_eq!(parsed.server_id, [10, 0, 2, 2]);
		// A reply parses into the lease options.
		let mut reply = [0u8; DHCP_PAYLOAD_MAX];
		let n = build_dhcp_reply(
			&mut reply,
			DHCP_MSG_ACK,
			XID,
			[10, 0, 2, 15],
			MAC,
			[10, 0, 2, 2],
			[255, 255, 255, 0],
			[10, 0, 2, 2],
			3600,
		)
		.expect("reply");
		let parsed = parse_dhcp_packet(&reply[..n]).expect("parse reply");
		assert_eq!(parsed.op, DHCP_OP_REPLY);
		assert_eq!(parsed.msg_type, DHCP_MSG_ACK);
		assert_eq!(parsed.yiaddr, [10, 0, 2, 15]);
		assert_eq!(parsed.server_id, [10, 0, 2, 2]);
		assert!(parsed.has_mask && parsed.has_router && parsed.has_lease);
		assert_eq!(parsed.subnet_mask, [255, 255, 255, 0]);
		assert_eq!(parsed.router, [10, 0, 2, 2]);
		assert_eq!(parsed.lease_time, 3600);
		let mut tiny = [0u8; 32];
		assert_eq!(build_dhcp_packet(&mut tiny, DHCP_MSG_DISCOVER, XID, [0; 4], MAC, None, None), Err(NicError::BufferTooSmall));
	}

	#[test]
	fn dhcp_parse_refuses_malformed_packets() {
		let mut buf = [0u8; DHCP_PAYLOAD_MAX];
		let n = build_dhcp_packet(&mut buf, DHCP_MSG_DISCOVER, XID, [0; 4], MAC, None, None).expect("discover");
		assert_eq!(parse_dhcp_packet(&buf[..n]), Err(NicError::BadPacket));
		let mut bad_magic = buf;
		bad_magic[236] = 0;
		assert_eq!(parse_dhcp_request(&bad_magic[..n]), Err(NicError::BadPacket));
		let mut bad_op = buf;
		bad_op[0] = DHCP_OP_REPLY;
		assert_eq!(parse_dhcp_request(&bad_op[..n]), Err(NicError::BadPacket));
		let mut offer = [0u8; DHCP_PAYLOAD_MAX];
		let rn = build_dhcp_reply(
			&mut offer,
			DHCP_MSG_OFFER,
			XID,
			[10, 0, 2, 15],
			MAC,
			[10, 0, 2, 2],
			[255, 255, 255, 0],
			[10, 0, 2, 2],
			60,
		)
		.expect("offer");
		let mut reply_as_request = offer;
		reply_as_request[0] = DHCP_OP_REQUEST;
		assert_eq!(parse_dhcp_packet(&reply_as_request[..rn]), Err(NicError::BadPacket));
		let mut bad_htype = buf;
		bad_htype[1] = 6;
		assert_eq!(parse_dhcp_request(&bad_htype[..n]), Err(NicError::BadPacket));
		assert_eq!(parse_dhcp_request(&buf[..100]), Err(NicError::BadPacket));
		// Options without a message type are refused.
		let mut no_type = [0u8; DHCP_PAYLOAD_MAX];
		no_type[..240].copy_from_slice(&buf[..240]);
		no_type[240] = OPT_SUBNET_MASK;
		no_type[241] = 4;
		no_type[242..246].copy_from_slice(&[255, 255, 255, 0]);
		no_type[246] = OPT_END;
		assert_eq!(parse_dhcp_request(&no_type[..247]), Err(NicError::BadPacket));
		// A truncated option length is refused.
		let mut short_opt = buf;
		short_opt[241] = 200;
		assert_eq!(parse_dhcp_request(&short_opt[..n]), Err(NicError::BadPacket));
	}

	#[test]
	fn mock_nic_frames_offer_and_ack_over_udp() {
		let mut nic = MockNic::new(MAC);
		let mut client = DhcpClient::new(MAC, XID);
		assert_eq!(client.start(&mut nic), Ok(DhcpState::Selecting));
		assert_eq!(nic.tx_count(), 1);
		let udp = parse_udp_frame(nic.last_tx()).expect("discover frame");
		assert_eq!(udp.src_port, DHCP_CLIENT_PORT);
		assert_eq!(udp.dst_port, DHCP_SERVER_PORT);
		assert_eq!(udp.dst_ip, [255; 4]);
		assert_eq!(udp.dst_mac, [0xff; 6]);
		assert_eq!(udp.src_mac, MAC);
		let discover = parse_dhcp_request(udp.payload).expect("discover");
		assert_eq!(discover.msg_type, DHCP_MSG_DISCOVER);
		// Poll 1 takes the OFFER and sends the REQUEST.
		assert_eq!(client.poll(&mut nic), Ok(DhcpState::Requesting));
		assert_eq!(nic.tx_count(), 2);
		assert!(nic.rx_pending());
		let request_frame = parse_udp_frame(nic.last_tx()).expect("request frame");
		let request = parse_dhcp_request(request_frame.payload).expect("request");
		assert_eq!(request.msg_type, DHCP_MSG_REQUEST);
		assert_eq!(request.requested_ip, [10, 0, 2, 15]);
		assert_eq!(request.server_id, [10, 0, 2, 2]);
		// Poll 2 takes the ACK and binds the lease.
		assert_eq!(client.poll(&mut nic), Ok(DhcpState::Bound));
		let lease = client.lease().expect("lease");
		assert_eq!(lease.ip, [10, 0, 2, 15]);
		assert_eq!(lease.subnet_mask, [255, 255, 255, 0]);
		assert_eq!(lease.router, [10, 0, 2, 2]);
		assert_eq!(lease.server_id, [10, 0, 2, 2]);
		assert_eq!(lease.lease_seconds, 86_400);
		assert_eq!(nic.rx_count(), 2);
		assert_eq!(client.poll(&mut nic), Ok(DhcpState::Bound));
	}

	#[test]
	fn dhcp_acquire_handles_leases_link_down_silence_and_nak() {
		// Custom lease and acquire in one call.
		let mut nic = MockNic::new(MAC).with_lease([192, 168, 4, 20], [192, 168, 4, 1], [255, 255, 255, 0], [192, 168, 4, 1], 7200);
		let mut client = DhcpClient::new(MAC, 0xABCD);
		let lease = client.acquire(&mut nic).expect("lease");
		assert_eq!(lease.ip, [192, 168, 4, 20]);
		assert_eq!(lease.lease_seconds, 7200);
		assert_eq!(client.state(), DhcpState::Bound);
		assert_eq!(nic.tx_count(), 2);
		// Link down refuses before sending.
		let mut down = MockNic::new(MAC);
		down.set_link_up(false);
		let mut c2 = DhcpClient::new(MAC, 1);
		assert_eq!(c2.start(&mut down), Err(NicError::LinkDown));
		assert_eq!(down.tx_count(), 0);
		// A wrong MAC is refused.
		let mut other = MockNic::new([0x52, 0x54, 0x00, 0x99, 0x99, 0x99]);
		let mut c3 = DhcpClient::new(MAC, 1);
		assert_eq!(c3.start(&mut other), Err(NicError::BadPacket));
		// A silent server times out with NoReply.
		let mut silent = MockNic::new(MAC);
		silent.set_silent(true);
		let mut c4 = DhcpClient::new(MAC, 2);
		assert_eq!(c4.acquire(&mut silent), Err(NicError::NoReply));
		assert_eq!(silent.tx_count(), 1);
		// A NAK fails the exchange.
		let mut nak = MockNic::new(MAC);
		nak.set_nak(true);
		let mut c5 = DhcpClient::new(MAC, 3);
		assert_eq!(c5.acquire(&mut nak), Err(NicError::NoReply));
		assert_eq!(c5.state(), DhcpState::Failed);
		assert!(c5.lease().is_none());
	}

	#[test]
	fn apply_lease_sets_route_interface_and_gateway() {
		let lease = DhcpLease {
			ip: [10, 0, 2, 15],
			subnet_mask: [255, 255, 255, 0],
			router: [10, 0, 2, 2],
			server_id: [10, 0, 2, 2],
			lease_seconds: 86_400,
		};
		let mut table = RouteTable::new();
		let index = apply_lease(&lease, &mut table).expect("apply");
		assert_eq!(index, 0);
		assert_eq!(table.interface_count(), 1);
		let iface = table.interface(0).expect("interface");
		assert_eq!(iface.ip, Ipv4Addr::new([10, 0, 2, 15]));
		assert_eq!(iface.prefix_len, 24);
		assert_eq!(table.gateway(), Some(Ipv4Addr::new([10, 0, 2, 2])));
		let on_link = table.lookup(Ipv4Addr::new([10, 0, 2, 99])).expect("on-link");
		assert!(on_link.on_link);
		let remote = table.lookup(Ipv4Addr::new([203, 0, 113, 1])).expect("gateway");
		assert_eq!(remote.next_hop, Ipv4Addr::new([10, 0, 2, 2]));
		// A lease without a router adds only the interface.
		let mut no_gateway = RouteTable::new();
		let lease_no_gw = DhcpLease {
			router: [0; 4],
			..lease
		};
		assert_eq!(apply_lease(&lease_no_gw, &mut no_gateway), Ok(0));
		assert!(no_gateway.gateway().is_none());
		// Bad masks and zero addresses are refused.
		let bad_mask = DhcpLease {
			subnet_mask: [255, 0, 255, 0],
			..lease
		};
		assert_eq!(apply_lease(&bad_mask, &mut RouteTable::new()), Err(NicError::BadPacket));
		let zero_ip = DhcpLease {
			ip: [0; 4],
			..lease
		};
		assert_eq!(apply_lease(&zero_ip, &mut RouteTable::new()), Err(NicError::BadPacket));
	}

	#[test]
	fn prefix_from_mask_handles_edges() {
		assert_eq!(prefix_from_mask([0, 0, 0, 0]), Ok(0));
		assert_eq!(prefix_from_mask([255, 255, 255, 0]), Ok(24));
		assert_eq!(prefix_from_mask([255, 255, 0, 0]), Ok(16));
		assert_eq!(prefix_from_mask([255, 255, 255, 255]), Ok(32));
		assert_eq!(prefix_from_mask([128, 0, 0, 0]), Ok(1));
		assert_eq!(prefix_from_mask([255, 0, 255, 0]), Err(NicError::BadPacket));
		assert_eq!(prefix_from_mask([0, 255, 0, 0]), Err(NicError::BadPacket));
		assert_eq!(NicError::LinkDown.code(), "JNIC_LINK_DOWN");
		assert_eq!(NicError::NoReply.code(), "JNIC_NO_REPLY");
	}
}

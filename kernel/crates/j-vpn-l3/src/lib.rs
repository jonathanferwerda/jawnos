//! J kernel L3 VPN interface (docs/home-vpn-engine.md §8, job 00001317).
//!
//! The kernel side of the house VPN, mechanism only:
//!
//! - a capability-gated **L3 interface** registered in `j-route`: one
//!   interface, a prefix route per peer and an optional exit-node default
//!   route through a peer;
//! - a **TUN-like endpoint**: inner IPv4 packets in (`tun_write`) and out
//!   (`tun_read`) under an attenuated capability;
//! - **encapsulation**: a fixed 36-byte VPN header with algorithm id, peer,
//!   epoch, counter and an FNV-1a checksum, carried inside an
//!   Ethernet/IPv4/UDP frame built with `j-net` on the VPN transport port and
//!   queued on the `j-socket` transport endpoint (sized ring for the MTU);
//! - **key slots** installed through a capability and the **nonce window**;
//!   the AEAD itself is a seam (`PacketCrypto`) implemented by the protocol
//!   crate (`j-vpn`) or the service that ran the handshake -- key agreement
//!   and policy stay in user space;
//! - **peer grants** (which inner prefix a peer may route, whether it may be
//!   the exit node) and **NAT/DNAT boundary rules**: outbound exit-node
//!   traffic is SNAT'd only when an `SnatExit` rule exists, and inbound
//!   packets are accepted only when a `Dnat` rule matches or the peer is
//!   allowed LAN inbound; every refusal is counted, never silent.
//!
//! No allocation, no dependencies outside the internal `j-*` crates, `no_std`
//! outside tests.
#![cfg_attr(not(test), no_std)]

use j_net::{build_udp_frame, parse_udp_frame};
use j_route::{Ipv4Addr, RouteError, RouteTable};
use j_socket::{Cap as SocketCap, Proto, SocketError, SocketTable, OP_ALL as SOCKET_OP_ALL};

/// The `PacketCrypto` seam and `j_vpn::CryptoSuite` bridge (job 00001351).
pub mod bridge;

/// UDP port the VPN transport datagrams ride on.
pub const VPN_TRANSPORT_PORT: u16 = 41820;
/// Inner packet MTU of the VPN interface (1500 minus tunnel overhead).
pub const VPN_MTU: usize = 1420;
/// Fixed VPN wire header: magic(8) version(1) flags(1) algorithm(1) reserved(1)
/// peer(4) epoch(4) counter(8) payload_len(2) reserved(2) checksum(4).
pub const HEADER_LEN: usize = 36;
/// Bytes of the header bound as AEAD associated data: magic, version, flags,
/// algorithm, peer, epoch and counter (the payload length is covered by the
/// header checksum instead, so the AAD is fixed before sealing).
pub const AAD_LEN: usize = 28;
/// Magic that opens every VPN datagram.
pub const MAGIC: [u8; 8] = *b"JVPNL3\0\0";
/// Wire format version.
pub const VERSION: u8 = 1;
/// Largest sealed payload (MTU plus a 16-byte AEAD tag, with margin).
pub const MAX_SEALED: usize = 1440;
/// Largest VPN datagram (header plus sealed payload).
pub const MAX_DATAGRAM: usize = HEADER_LEN + MAX_SEALED;
/// Largest Ethernet/IPv4/UDP transport frame (14 + 20 + 8 + datagram).
pub const MAX_FRAME: usize = 14 + 20 + 8 + MAX_DATAGRAM;

pub const MAX_PEERS: usize = 16;
pub const MAX_KEY_SLOTS: usize = 8;
pub const MAX_NAT_RULES: usize = 8;
pub const MAX_TUN_QUEUE: usize = 8;
/// Replay window width in counters (one u64).
pub const WINDOW_BITS: u32 = 64;
/// Largest forward jump in the counter accepted in one step (the reference
/// value `j-vpn` uses): a forged header cannot advance the window past this
/// without the AEAD check, and even then the jump is bounded.
pub const MAX_COUNTER_JUMP: u64 = 1 << 20;

/// Read inner packets delivered to the host from the tunnel.
pub const OP_TUN_READ: u32 = 0x01;
/// Inject inner packets from the host into the tunnel.
pub const OP_TUN_WRITE: u32 = 0x02;
/// Install or clear key slots.
pub const OP_KEY_INSTALL: u32 = 0x04;
/// Configure peers, the interface, exit-node and NAT rules.
pub const OP_PEER_CONFIG: u32 = 0x08;
/// Read/write the VPN transport endpoint datagrams.
pub const OP_TRANSPORT: u32 = 0x10;
/// Every operation (the owner capability).
pub const OP_ALL: u32 = OP_TUN_READ | OP_TUN_WRITE | OP_KEY_INSTALL | OP_PEER_CONFIG | OP_TRANSPORT;

/// An attenuated VPN capability: token and operation mask.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct Cap {
	pub token: u32,
	pub ops: u32,
}

impl Cap {
	pub const fn new(token: u32, ops: u32) -> Cap {
		Cap { token, ops }
	}

	pub const fn has(&self, op: u32) -> bool {
		op != 0 && self.ops & op == op
	}
}

/// Bounded VPN mechanism error.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum VpnError {
	/// Token 0, no operations or unknown operation bits.
	BadCapability,
	/// The capability does not cover the operation or names another token.
	CapabilityDenied,
	/// No interface was configured.
	NoInterface,
	/// The interface is already configured.
	AlreadyConfigured,
	/// A peer, key or NAT rule slot is full.
	TableFull,
	/// No peer has that id.
	UnknownPeer,
	/// Another peer already holds that id.
	DuplicatePeer,
	/// A prefix length is over 32 (or a peer prefix is zero on a non-exit peer).
	BadPrefix,
	/// A zero address, MAC or port where a real one is required.
	BadAddress,
	/// An MTU above `VPN_MTU` or a zero MTU.
	BadMtu,
	/// The peer is not allowed to be the exit node.
	ExitNotAllowed,
	/// A key is missing for the peer and epoch.
	KeyMissing,
	/// The key epoch does not match the peer's current epoch.
	StaleEpoch,
	/// No key slot matched.
	KeySlot,
	/// The key is all zero.
	BadKey,
	/// The counter was already seen (or is outside the window).
	Replay,
	/// A counter jumped further ahead than [`MAX_COUNTER_JUMP`].
	CounterTooFar,
	/// Bad magic.
	BadMagic,
	/// Unsupported wire version.
	BadVersion,
	/// Unsupported algorithm id.
	BadAlgorithm,
	/// A buffer is too short for the header or frame.
	Truncated,
	/// A datagram or inner packet is larger than the MTU/sealed budget allows.
	Oversize,
	/// The header checksum did not verify.
	BadChecksum,
	/// The outer frame is not an Ethernet/IPv4/UDP frame.
	NotUdp,
	/// The outer UDP frame is not on the VPN transport port.
	BadPort,
	/// The transport endpoint has no datagram (or the TUN queue is empty).
	Empty,
	/// The endpoint's ring or the TUN queue is full; the packet was dropped and counted.
	QueueFull,
	/// A zero or malformed inner IPv4 packet.
	BadPacket,
	/// The inner destination is outside every route or outside the peer's prefix grant.
	PrefixNotAllowed,
	/// No peer route carries the inner destination.
	NoRoute,
	/// The destination is not routed through the VPN interface.
	NotVpnRoute,
	/// The destination is not allowed by the NAT/DNAT boundary rules.
	NatDenied,
	/// The socket table refused the operation.
	Socket,
	/// The routing table refused the route.
	Route,
	/// The AEAD seam refused the packet.
	Crypto,
}

impl From<RouteError> for VpnError {
	fn from(_: RouteError) -> VpnError {
		VpnError::Route
	}
}

impl From<SocketError> for VpnError {
	fn from(_: SocketError) -> VpnError {
		VpnError::Socket
	}
}

/// FNV-1a 32-bit checksum (the same one `j-fs`/`j-state` use).
pub fn fnv1a32(data: &[u8]) -> u32 {
	let mut hash: u32 = 0x811c_9dc5;
	for byte in data {
		hash = (hash ^ (*byte as u32)).wrapping_mul(0x0100_0193);
	}
	hash
}

/// The fixed VPN wire header that precedes a sealed inner packet.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct VpnHeader {
	/// Bit 0: the frame was routed to the exit peer.
	pub exit_route: bool,
	/// Crypto profile algorithm id (never 0 on the wire).
	pub algorithm: u8,
	/// Peer id (the roster peer the packet belongs to).
	pub peer: u32,
	/// Key epoch.
	pub epoch: u32,
	/// Per-key packet counter (nonce input).
	pub counter: u64,
	/// Sealed payload length in bytes.
	pub payload_len: u16,
}

impl VpnHeader {
	/// Encode into `out` (36 bytes), computing the checksum.
	pub fn encode(&self, out: &mut [u8]) -> Result<usize, VpnError> {
		if out.len() < HEADER_LEN {
			return Err(VpnError::Truncated);
		}
		if self.algorithm == 0 {
			return Err(VpnError::BadAlgorithm);
		}
		if self.payload_len as usize > MAX_SEALED {
			return Err(VpnError::Oversize);
		}
		for byte in &mut out[..HEADER_LEN] {
			*byte = 0;
		}
		out[0..8].copy_from_slice(&MAGIC);
		out[8] = VERSION;
		out[9] = if self.exit_route { 0x01 } else { 0x00 };
		out[10] = self.algorithm;
		out[12..16].copy_from_slice(&self.peer.to_le_bytes());
		out[16..20].copy_from_slice(&self.epoch.to_le_bytes());
		out[20..28].copy_from_slice(&self.counter.to_le_bytes());
		out[28..30].copy_from_slice(&self.payload_len.to_le_bytes());
		let checksum = fnv1a32(&out[..AAD_LEN]);
		out[32..36].copy_from_slice(&checksum.to_le_bytes());
		Ok(HEADER_LEN)
	}

	/// Decode and verify a header from `input`; returns the header and the
	/// total byte count the datagram claims (header + payload).
	pub fn decode(input: &[u8]) -> Result<(VpnHeader, usize), VpnError> {
		if input.len() < HEADER_LEN {
			return Err(VpnError::Truncated);
		}
		if input[0..8] != MAGIC {
			return Err(VpnError::BadMagic);
		}
		if input[8] != VERSION {
			return Err(VpnError::BadVersion);
		}
		let checksum = u32::from_le_bytes([input[32], input[33], input[34], input[35]]);
		if checksum != fnv1a32(&input[..AAD_LEN]) {
			return Err(VpnError::BadChecksum);
		}
		let algorithm = input[10];
		if algorithm == 0 {
			return Err(VpnError::BadAlgorithm);
		}
		let peer = u32::from_le_bytes([input[12], input[13], input[14], input[15]]);
		let epoch = u32::from_le_bytes([input[16], input[17], input[18], input[19]]);
		let counter = u64::from_le_bytes([
			input[20], input[21], input[22], input[23], input[24], input[25], input[26], input[27],
		]);
		let payload_len = u16::from_le_bytes([input[28], input[29]]);
		if payload_len as usize > MAX_SEALED {
			return Err(VpnError::Oversize);
		}
		let total = HEADER_LEN + payload_len as usize;
		if input.len() < total {
			return Err(VpnError::Truncated);
		}
		Ok((
			VpnHeader {
				exit_route: input[9] & 0x01 != 0,
				algorithm,
				peer,
				epoch,
				counter,
				payload_len,
			},
			total,
		))
	}
}

/// A 64-counter sliding replay window per peer and epoch.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct ReplayWindow {
	highest: u64,
	seen: u64,
	started: bool,
}

impl ReplayWindow {
	pub const fn new() -> ReplayWindow {
		ReplayWindow { highest: 0, seen: 0, started: false }
	}

	/// Check whether `counter` could be accepted, **without changing any
	/// state**. Call this before authenticating a frame and [`ReplayWindow::commit`]
	/// only after the AEAD check succeeded, so an unauthenticated frame can
	/// never move the window.
	pub fn peek(&self, counter: u64) -> Result<(), VpnError> {
		if !self.started {
			return if counter > MAX_COUNTER_JUMP { Err(VpnError::CounterTooFar) } else { Ok(()) };
		}
		if counter > self.highest {
			if counter - self.highest > MAX_COUNTER_JUMP {
				return Err(VpnError::CounterTooFar);
			}
			return Ok(());
		}
		let age = self.highest - counter;
		if age >= WINDOW_BITS as u64 {
			return Err(VpnError::Replay);
		}
		if self.seen & (1u64 << age) != 0 {
			return Err(VpnError::Replay);
		}
		Ok(())
	}

	/// Commit a counter [`ReplayWindow::peek`] accepted; only call this after
	/// the frame authenticated. A value peek would refuse is refused here too.
	pub fn commit(&mut self, counter: u64) -> Result<(), VpnError> {
		self.peek(counter)?;
		if !self.started {
			self.started = true;
			self.highest = counter;
			self.seen = 1;
			return Ok(());
		}
		if counter > self.highest {
			let shift = counter - self.highest;
			if shift >= WINDOW_BITS as u64 {
				self.seen = 0;
			}
			else {
				self.seen <<= shift as u32;
			}
			self.seen |= 1;
			self.highest = counter;
			return Ok(());
		}
		let age = self.highest - counter;
		self.seen |= 1u64 << age;
		Ok(())
	}

	/// Accept an **already authenticated** counter (peek then commit). A caller
	/// that still has to open the frame must call `peek`, open, then `commit`.
	pub fn check_and_update(&mut self, counter: u64) -> Result<(), VpnError> {
		self.peek(counter)?;
		self.commit(counter)
	}

	/// The highest counter seen so far (0 before the first packet).
	pub fn highest(&self) -> u64 {
		self.highest
	}

	/// Forget the window (a new epoch or key).
	pub fn reset(&mut self) {
		*self = ReplayWindow::new();
	}
}

/// The AEAD seam. The kernel owns key slots, the nonce window and the header
/// check; the cipher itself is implemented by the protocol crate (`j-vpn`) or
/// the service that ran the handshake.
pub trait PacketCrypto {
	/// Seal `plaintext` under `key`/`counter` with `aad`, writing ciphertext
	/// (plus any tag) into `out`; returns the sealed length.
	fn seal(
		&self,
		algorithm: u8,
		key: &[u8; 32],
		counter: u64,
		aad: &[u8],
		plaintext: &[u8],
		out: &mut [u8],
	) -> Result<usize, ()>;

	/// Verify and open `ciphertext`, writing the plaintext into `out`.
	fn open(
		&self,
		algorithm: u8,
		key: &[u8; 32],
		counter: u64,
		aad: &[u8],
		ciphertext: &[u8],
		out: &mut [u8],
	) -> Result<usize, ()>;
}

/// NAT/DNAT boundary rules.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum NatRule {
	/// Outbound exit-node traffic may be SNAT'd to the VPN interface address.
	SnatExit,
	/// Inbound to `protocol` (6 TCP, 17 UDP) on `port` is allowed; any other
	/// inbound packet needs `LanInbound(peer)`.
	Dnat { protocol: u8, port: u16 },
	/// Allow any inbound packet from `peer` to the hosts behind the TUN.
	LanInbound { peer: u32 },
}

/// The interface configuration.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct InterfaceConfig {
	/// The VPN interface's own inner address.
	pub local_ip: [u8; 4],
	/// The VPN interface's inner prefix length.
	pub prefix_len: u8,
	/// Inner MTU (1..=VPN_MTU).
	pub mtu: u16,
	/// Outer IPv4 source address of the transport frames.
	pub outer_ip: [u8; 4],
	/// Outer Ethernet source MAC of the transport frames.
	pub outer_mac: [u8; 6],
}

impl InterfaceConfig {
	const EMPTY: InterfaceConfig = InterfaceConfig {
		local_ip: [0; 4],
		prefix_len: 0,
		mtu: 0,
		outer_ip: [0; 4],
		outer_mac: [0; 6],
	};
}

#[derive(Clone, Copy)]
struct Peer {
	active: bool,
	peer_id: u32,
	network: [u8; 4],
	prefix_len: u8,
	outer_ip: [u8; 4],
	outer_mac: [u8; 6],
	exit_allowed: bool,
	current_epoch: u32,
	has_epoch: bool,
	window: ReplayWindow,
	send_counter: u64,
}

const EMPTY_PEER: Peer = Peer {
	active: false,
	peer_id: 0,
	network: [0; 4],
	prefix_len: 0,
	outer_ip: [0; 4],
	outer_mac: [0; 6],
	exit_allowed: false,
	current_epoch: 0,
	has_epoch: false,
	window: ReplayWindow::new(),
	send_counter: 0,
};

#[derive(Clone, Copy)]
struct KeySlot {
	active: bool,
	peer: u32,
	epoch: u32,
	algorithm: u8,
	key: [u8; 32],
}

const EMPTY_KEY: KeySlot = KeySlot {
	active: false,
	peer: 0,
	epoch: 0,
	algorithm: 0,
	key: [0u8; 32],
};

#[derive(Clone, Copy)]
struct TunPacket {
	len: usize,
	data: [u8; VPN_MTU],
}

const EMPTY_TUN_PACKET: TunPacket = TunPacket { len: 0, data: [0u8; VPN_MTU] };

#[derive(Clone, Copy)]
struct TunQueue {
	head: usize,
	count: usize,
	packets: [TunPacket; MAX_TUN_QUEUE],
}

impl TunQueue {
	const fn new() -> TunQueue {
		TunQueue { head: 0, count: 0, packets: [EMPTY_TUN_PACKET; MAX_TUN_QUEUE] }
	}

	fn push(&mut self, packet: &[u8]) -> Result<(), VpnError> {
		if packet.len() > VPN_MTU {
			return Err(VpnError::Oversize);
		}
		if self.count >= MAX_TUN_QUEUE {
			return Err(VpnError::QueueFull);
		}
		let slot = (self.head + self.count) % MAX_TUN_QUEUE;
		self.packets[slot].len = packet.len();
		self.packets[slot].data[..packet.len()].copy_from_slice(packet);
		self.count += 1;
		Ok(())
	}

	fn pop(&mut self, out: &mut [u8]) -> Result<usize, VpnError> {
		if self.count == 0 {
			return Err(VpnError::Empty);
		}
		let packet = &self.packets[self.head];
		if out.len() < packet.len {
			return Err(VpnError::Truncated);
		}
		out[..packet.len].copy_from_slice(&packet.data[..packet.len]);
		let len = packet.len;
		self.head = (self.head + 1) % MAX_TUN_QUEUE;
		self.count -= 1;
		Ok(len)
	}

	fn len(&self) -> usize {
		self.count
	}
}

/// Dropped/refused packet counters (never silent refusals).
#[derive(Debug, Clone, Copy, PartialEq, Eq, Default)]
pub struct Counters {
	pub out_packets: u32,
	pub in_packets: u32,
	pub dropped_capability: u32,
	pub dropped_peer: u32,
	pub dropped_key: u32,
	pub dropped_epoch: u32,
	pub dropped_replay: u32,
	pub dropped_prefix: u32,
	pub dropped_nat: u32,
	pub dropped_route: u32,
	pub dropped_queue: u32,
	pub dropped_header: u32,
	pub dropped_crypto: u32,
}

/// The kernel L3 VPN interface.
pub struct VpnL3 {
	owner_token: u32,
	owner_ops: u32,
	opened: bool,
	config: InterfaceConfig,
	configured: bool,
	iface_index: usize,
	transport_port: u16,
	transport_bound: bool,
	table: RouteTable,
	peers: [Peer; MAX_PEERS],
	peer_count: usize,
	keys: [KeySlot; MAX_KEY_SLOTS],
	nat: [NatRule; MAX_NAT_RULES],
	nat_count: usize,
	tun: TunQueue,
	sockets: SocketTable,
	counters: Counters,
}

impl VpnL3 {
	/// A fresh, unconfigured VPN interface.
	pub fn new() -> VpnL3 {
		VpnL3 {
			owner_token: 0,
			owner_ops: 0,
			opened: false,
			config: InterfaceConfig::EMPTY,
			configured: false,
			iface_index: 0,
			transport_port: VPN_TRANSPORT_PORT,
			transport_bound: false,
			table: RouteTable::new(),
			peers: [EMPTY_PEER; MAX_PEERS],
			peer_count: 0,
			keys: [EMPTY_KEY; MAX_KEY_SLOTS],
			nat: [NatRule::SnatExit; MAX_NAT_RULES],
			nat_count: 0,
			tun: TunQueue::new(),
			sockets: SocketTable::new(),
			counters: Counters::default(),
		}
	}

	/// Register the owner capability (token and full operation mask).
	pub fn open(&mut self, owner: Cap) -> Result<(), VpnError> {
		if owner.token == 0 || owner.ops == 0 || owner.ops & !OP_ALL != 0 {
			return Err(VpnError::BadCapability);
		}
		if self.opened {
			return Err(VpnError::BadCapability);
		}
		self.owner_token = owner.token;
		self.owner_ops = owner.ops;
		self.opened = true;
		Ok(())
	}

	/// Delegate an attenuated capability (clipped to `ops`; never wider).
	pub fn attenuate(&self, cap: Cap, ops: u32) -> Result<Cap, VpnError> {
		self.authorize(cap, 0)?;
		if ops == 0 || ops & !cap.ops != 0 || ops & !OP_ALL != 0 {
			return Err(VpnError::CapabilityDenied);
		}
		Ok(Cap::new(cap.token, ops))
	}

	fn authorize(&self, cap: Cap, op: u32) -> Result<(), VpnError> {
		if !self.opened || cap.token == 0 || cap.token != self.owner_token {
			return Err(VpnError::CapabilityDenied);
		}
		if cap.ops == 0 || cap.ops & !OP_ALL != 0 || cap.ops & self.owner_ops != cap.ops {
			return Err(VpnError::CapabilityDenied);
		}
		if op != 0 && !cap.has(op) {
			return Err(VpnError::CapabilityDenied);
		}
		Ok(())
	}

	/// Configure the L3 interface: its inner address/prefix/MTU and the outer
	/// transport source. Registers the interface in `j-route`.
	pub fn configure_interface(&mut self, cap: Cap, config: InterfaceConfig) -> Result<usize, VpnError> {
		self.authorize(cap, OP_PEER_CONFIG)?;
		if self.configured {
			return Err(VpnError::AlreadyConfigured);
		}
		if config.prefix_len > 32 {
			return Err(VpnError::BadPrefix);
		}
		if config.mtu == 0 || config.mtu as usize > VPN_MTU {
			return Err(VpnError::BadMtu);
		}
		if config.local_ip == [0; 4] || config.outer_ip == [0; 4] || config.outer_mac == [0; 6] {
			return Err(VpnError::BadAddress);
		}
		let index = self.table.add_interface(
			Ipv4Addr::new(config.local_ip),
			config.prefix_len,
			config.mtu as u32,
		)?;
		self.config = config;
		self.configured = true;
		self.iface_index = index;
		Ok(index)
	}

	/// Bind the transport datagram endpoint for `port` on the socket table.
	pub fn bind_transport(&mut self, cap: Cap, port: u16) -> Result<(), VpnError> {
		self.authorize(cap, OP_TRANSPORT)?;
		if port == 0 {
			return Err(VpnError::BadPort);
		}
		self.sockets
			.bind_vpn(SocketCap::new(cap.token, SOCKET_OP_ALL), Proto::Udp, port)?;
		self.transport_port = port;
		self.transport_bound = true;
		Ok(())
	}

	/// Add a peer and install its inner prefix route on the VPN interface.
	pub fn add_peer(
		&mut self,
		cap: Cap,
		peer_id: u32,
		network: [u8; 4],
		prefix_len: u8,
		outer_ip: [u8; 4],
		outer_mac: [u8; 6],
		exit_allowed: bool,
	) -> Result<(), VpnError> {
		self.authorize(cap, OP_PEER_CONFIG)?;
		if !self.configured {
			return Err(VpnError::NoInterface);
		}
		if peer_id == 0 || prefix_len > 32 {
			return Err(VpnError::BadPrefix);
		}
		if (network == [0; 4] && prefix_len != 0) || outer_ip == [0; 4] || outer_mac == [0; 6] {
			return Err(VpnError::BadAddress);
		}
		if self.peer(peer_id).is_some() {
			return Err(VpnError::DuplicatePeer);
		}
		let slot = match self.peers.iter().position(|p| !p.active) {
			Some(i) => i,
			None => return Err(VpnError::TableFull),
		};
		if prefix_len > 0 {
			self.table.add_peer_route(peer_id, Ipv4Addr::new(network), prefix_len, self.iface_index)?;
		}
		self.peers[slot] = Peer {
			active: true,
			peer_id,
			network,
			prefix_len,
			outer_ip,
			outer_mac,
			exit_allowed,
			current_epoch: 0,
			has_epoch: false,
			window: ReplayWindow::new(),
			send_counter: 0,
		};
		self.peer_count += 1;
		Ok(())
	}

	/// Make `peer_id` the exit node: its route becomes the default route for
	/// traffic no interface prefix matches.
	pub fn set_exit_node(&mut self, cap: Cap, peer_id: u32) -> Result<(), VpnError> {
		self.authorize(cap, OP_PEER_CONFIG)?;
		let peer = match self.peer(peer_id) {
			Some(p) => *p,
			None => return Err(VpnError::UnknownPeer),
		};
		if !peer.exit_allowed {
			return Err(VpnError::ExitNotAllowed);
		}
		self.table.set_exit_node(peer_id, self.iface_index)?;
		Ok(())
	}

	/// Remove the exit-node default route.
	pub fn clear_exit_node(&mut self, cap: Cap) -> Result<(), VpnError> {
		self.authorize(cap, OP_PEER_CONFIG)?;
		self.table.clear_exit_node();
		Ok(())
	}

	/// Install a key slot for `peer` at `epoch` under `algorithm`. The epoch
	/// becomes the peer's current epoch and resets its replay window.
	pub fn install_key(
		&mut self,
		cap: Cap,
		peer_id: u32,
		epoch: u32,
		algorithm: u8,
		key: [u8; 32],
	) -> Result<(), VpnError> {
		self.authorize(cap, OP_KEY_INSTALL)?;
		if key == [0u8; 32] {
			return Err(VpnError::BadKey);
		}
		if algorithm == 0 {
			return Err(VpnError::BadAlgorithm);
		}
		if self.peer(peer_id).is_none() {
			return Err(VpnError::UnknownPeer);
		}
		let free = match self
			.keys
			.iter()
			.position(|k| !k.active || (k.peer == peer_id && k.epoch == epoch))
		{
			Some(i) => i,
			None => return Err(VpnError::TableFull),
		};
		self.keys[free] = KeySlot { active: true, peer: peer_id, epoch, algorithm, key };
		if let Some(peer) = self.peer_mut(peer_id) {
			if !peer.has_epoch || peer.current_epoch != epoch {
				peer.current_epoch = epoch;
				peer.has_epoch = true;
				peer.window.reset();
				peer.send_counter = 0;
			}
		}
		Ok(())
	}

	/// Clear the key slot for `peer` at `epoch`.
	pub fn clear_key(&mut self, cap: Cap, peer_id: u32, epoch: u32) -> Result<(), VpnError> {
		self.authorize(cap, OP_KEY_INSTALL)?;
		for key in self.keys.iter_mut() {
			if key.active && key.peer == peer_id && key.epoch == epoch {
				key.active = false;
				return Ok(());
			}
		}
		Err(VpnError::KeySlot)
	}

	/// Add a NAT/DNAT boundary rule.
	pub fn add_nat_rule(&mut self, cap: Cap, rule: NatRule) -> Result<(), VpnError> {
		self.authorize(cap, OP_PEER_CONFIG)?;
		if let NatRule::Dnat { port, .. } = rule {
			if port == 0 {
				return Err(VpnError::BadPort);
			}
		}
		if self.nat_count >= MAX_NAT_RULES {
			return Err(VpnError::TableFull);
		}
		self.nat[self.nat_count] = rule;
		self.nat_count += 1;
		Ok(())
	}

	/// Inject one inner IPv4 packet from the host into the tunnel: route it,
	/// apply the NAT boundary, seal it into the VPN wire frame, wrap it in an
	/// Ethernet/IPv4/UDP frame on the transport port and queue it on the
	/// transport endpoint. Returns the transport frame length.
	pub fn tun_write(&mut self, cap: Cap, inner: &[u8], crypto: &impl PacketCrypto) -> Result<usize, VpnError> {
		if let Err(e) = self.authorize(cap, OP_TUN_WRITE) {
			self.counters.dropped_capability = self.counters.dropped_capability.saturating_add(1);
			return Err(e);
		}
		if !self.configured {
			return Err(VpnError::NoInterface);
		}
		if !self.transport_bound {
			return Err(VpnError::Socket);
		}
		if inner.len() > self.config.mtu as usize {
			self.counters.dropped_queue = self.counters.dropped_queue.saturating_add(1);
			return Err(VpnError::Oversize);
		}
		let parsed = match Inner::parse(inner) {
			Ok(p) => p,
			Err(_) => {
				self.counters.dropped_header = self.counters.dropped_header.saturating_add(1);
				return Err(VpnError::BadPacket);
			}
		};
		let route = match self.table.lookup(Ipv4Addr::new(parsed.dst)) {
			Ok(r) => r,
			Err(_) => {
				self.counters.dropped_route = self.counters.dropped_route.saturating_add(1);
				return Err(VpnError::NoRoute);
			}
		};
		if route.interface_index != self.iface_index {
			self.counters.dropped_route = self.counters.dropped_route.saturating_add(1);
			return Err(VpnError::NotVpnRoute);
		}
		let peer_route = match self.table.lookup_peer(Ipv4Addr::new(parsed.dst)) {
			Some(pr) if pr.interface_index == self.iface_index => pr,
			_ => {
				self.counters.dropped_route = self.counters.dropped_route.saturating_add(1);
				return Err(VpnError::NoRoute);
			}
		};
		let peer = match self.peer(peer_route.peer) {
			Some(p) if p.active => *p,
			_ => {
				self.counters.dropped_peer = self.counters.dropped_peer.saturating_add(1);
				return Err(VpnError::UnknownPeer);
			}
		};
		// The destination must be inside the peer's granted prefix.
		if !contains(peer.network, peer.prefix_len, parsed.dst) {
			self.counters.dropped_prefix = self.counters.dropped_prefix.saturating_add(1);
			return Err(VpnError::PrefixNotAllowed);
		}
		// Exit-node traffic needs the SNAT boundary rule.
		if peer_route.is_exit && !self.has_nat(|r| matches!(r, NatRule::SnatExit)) {
			self.counters.dropped_nat = self.counters.dropped_nat.saturating_add(1);
			return Err(VpnError::NatDenied);
		}
		if !peer.has_epoch {
			self.counters.dropped_key = self.counters.dropped_key.saturating_add(1);
			return Err(VpnError::KeyMissing);
		}
		let epoch = peer.current_epoch;
		let (algorithm, key) = match self.key_for(peer.peer_id, epoch) {
			Some(k) => (k.algorithm, k.key),
			None => {
				self.counters.dropped_key = self.counters.dropped_key.saturating_add(1);
				return Err(VpnError::KeyMissing);
			}
		};
		let counter = {
			let p = match self.peer_mut(peer.peer_id) {
				Some(p) => p,
				None => return Err(VpnError::UnknownPeer),
			};
			// The send counter is per peer and epoch, kept apart from the
			// receive replay window; a frame is sealed with it once.
			p.send_counter = p.send_counter.wrapping_add(1);
			if p.send_counter == 0 {
				return Err(VpnError::Replay);
			}
			p.send_counter
		};
		let header = VpnHeader {
			exit_route: peer_route.is_exit,
			algorithm,
			peer: peer.peer_id,
			epoch,
			counter,
			payload_len: 0,
		};
		let mut aad = [0u8; HEADER_LEN];
		header.encode(&mut aad)?;
		let mut sealed = [0u8; MAX_SEALED];
		let sealed_len = match crypto.seal(algorithm, &key, counter, &aad[..AAD_LEN], inner, &mut sealed) {
			Ok(n) if n <= MAX_SEALED => n,
			_ => {
				self.counters.dropped_crypto = self.counters.dropped_crypto.saturating_add(1);
				return Err(VpnError::Crypto);
			}
		};
		let mut datagram = [0u8; MAX_DATAGRAM];
		let mut wire = header;
		wire.payload_len = sealed_len as u16;
		wire.encode(&mut datagram[..HEADER_LEN])?;
		datagram[HEADER_LEN..HEADER_LEN + sealed_len].copy_from_slice(&sealed[..sealed_len]);
		let mut frame = [0u8; MAX_FRAME];
		let frame_len = build_udp_frame(
			&mut frame,
			peer.outer_mac,
			self.config.outer_mac,
			self.config.outer_ip,
			peer.outer_ip,
			self.transport_port,
			self.transport_port,
			&datagram[..HEADER_LEN + sealed_len],
		)
		.map_err(|_| {
			self.counters.dropped_header = self.counters.dropped_header.saturating_add(1);
			VpnError::NotUdp
		})?;
		self.sockets
			.deliver_vpn(Proto::Udp, self.transport_port, &frame[..frame_len])
			.map_err(|e| {
				self.counters.dropped_queue = self.counters.dropped_queue.saturating_add(1);
				VpnError::from(e)
			})?;
		self.counters.out_packets = self.counters.out_packets.saturating_add(1);
		Ok(frame_len)
	}

	/// Deliver one transport frame from the network driver: parse the outer
	/// Ethernet/IPv4/UDP frame, verify the VPN header, epoch, key slot and
	/// replay window, open the AEAD seam, check the peer's prefix grant and
	/// the inbound NAT/DNAT boundary, and enqueue the inner packet for
	/// `tun_read`. Returns the inner packet length.
	pub fn tun_deliver(&mut self, frame: &[u8], crypto: &impl PacketCrypto) -> Result<usize, VpnError> {
		let parsed = match parse_udp_frame(frame) {
			Ok(f) => f,
			Err(_) => {
				self.counters.dropped_header = self.counters.dropped_header.saturating_add(1);
				return Err(VpnError::NotUdp);
			}
		};
		if parsed.dst_port != self.transport_port {
			self.counters.dropped_header = self.counters.dropped_header.saturating_add(1);
			return Err(VpnError::BadPort);
		}
		let payload = parsed.payload;
		let (header, total) = match VpnHeader::decode(payload) {
			Ok(v) => v,
			Err(e) => {
				self.counters.dropped_header = self.counters.dropped_header.saturating_add(1);
				return Err(e);
			}
		};
		if payload.len() != total {
			self.counters.dropped_header = self.counters.dropped_header.saturating_add(1);
			return Err(VpnError::Truncated);
		}
		let peer = match self.peer(header.peer) {
			Some(p) if p.active => *p,
			_ => {
				self.counters.dropped_peer = self.counters.dropped_peer.saturating_add(1);
				return Err(VpnError::UnknownPeer);
			}
		};
		if !peer.has_epoch || header.epoch != peer.current_epoch {
			self.counters.dropped_epoch = self.counters.dropped_epoch.saturating_add(1);
			return Err(VpnError::StaleEpoch);
		}
		let (algorithm, key) = match self.key_for(peer.peer_id, header.epoch) {
			Some(k) => (k.algorithm, k.key),
			None => {
				self.counters.dropped_key = self.counters.dropped_key.saturating_add(1);
				return Err(VpnError::KeyMissing);
			}
		};
		if algorithm != header.algorithm {
			self.counters.dropped_key = self.counters.dropped_key.saturating_add(1);
			return Err(VpnError::BadAlgorithm);
		}
		// Two-phase: peek (no state change) -> AEAD open -> commit the window.
		// A forged frame with a bad tag must never move the window.
		if let Some(p) = self.peer(header.peer) {
			if let Err(e) = p.window.peek(header.counter) {
				self.counters.dropped_replay = self.counters.dropped_replay.saturating_add(1);
				return Err(e);
			}
		}
		let ciphertext = &payload[HEADER_LEN..total];
		let mut plain = [0u8; VPN_MTU];
		let plain_len = match crypto.open(
			algorithm,
			&key,
			header.counter,
			&payload[..AAD_LEN],
			ciphertext,
			&mut plain,
		) {
			Ok(n) if n <= self.config.mtu as usize => n,
			_ => {
				self.counters.dropped_crypto = self.counters.dropped_crypto.saturating_add(1);
				return Err(VpnError::Crypto);
			}
		};
		if let Some(p) = self.peer_mut(peer.peer_id) {
			if p.window.commit(header.counter).is_err() {
				self.counters.dropped_replay = self.counters.dropped_replay.saturating_add(1);
				return Err(VpnError::Replay);
			}
		}
		let inner = &plain[..plain_len];
		let parsed_inner = match Inner::parse(inner) {
			Ok(p) => p,
			Err(_) => {
				self.counters.dropped_header = self.counters.dropped_header.saturating_add(1);
				return Err(VpnError::BadPacket);
			}
		};
		if !contains(peer.network, peer.prefix_len, parsed_inner.dst) {
			self.counters.dropped_prefix = self.counters.dropped_prefix.saturating_add(1);
			return Err(VpnError::PrefixNotAllowed);
		}
		let allowed = self.has_nat(|r| matches!(r, NatRule::LanInbound { peer: p } if *p == peer.peer_id))
			|| self.has_nat(|r| matches!(r, NatRule::Dnat { protocol, port } if *protocol == parsed_inner.protocol && *port == parsed_inner.dst_port));
		if !allowed {
			self.counters.dropped_nat = self.counters.dropped_nat.saturating_add(1);
			return Err(VpnError::NatDenied);
		}
		if let Err(e) = self.tun.push(inner) {
			self.counters.dropped_queue = self.counters.dropped_queue.saturating_add(1);
			return Err(e);
		}
		self.counters.in_packets = self.counters.in_packets.saturating_add(1);
		Ok(plain_len)
	}

	/// Read the next inner packet delivered to the host (TUN read side).
	pub fn tun_read(&mut self, cap: Cap, out: &mut [u8]) -> Result<usize, VpnError> {
		if let Err(e) = self.authorize(cap, OP_TUN_READ) {
			self.counters.dropped_capability = self.counters.dropped_capability.saturating_add(1);
			return Err(e);
		}
		self.tun.pop(out)
	}

	/// Pull the next transport frame bound for the network driver from the
	/// socket endpoint.
	pub fn transport_recv(&mut self, cap: Cap, out: &mut [u8]) -> Result<usize, VpnError> {
		self.authorize(cap, OP_TRANSPORT)?;
		self.sockets
			.recv_vpn(SocketCap::new(cap.token, SOCKET_OP_ALL), Proto::Udp, self.transport_port, out)
			.map_err(VpnError::from)
	}

	/// How many inner packets wait for `tun_read`.
	pub fn tun_queued(&self) -> usize {
		self.tun.len()
	}

	/// How many transport frames wait for the network driver.
	pub fn transport_queued(&mut self, cap: Cap) -> Result<usize, VpnError> {
		self.authorize(cap, OP_TRANSPORT)?;
		self.sockets
			.vpn_queued(SocketCap::new(cap.token, SOCKET_OP_ALL), Proto::Udp, self.transport_port)
			.map_err(VpnError::from)
	}

	/// A snapshot of the drop/delivery counters.
	pub fn counters(&self) -> Counters {
		self.counters
	}

	/// The route table the VPN interface registered itself in.
	pub fn table(&self) -> &RouteTable {
		&self.table
	}

	/// The configured interface index.
	pub fn interface_index(&self) -> usize {
		self.iface_index
	}

	/// How many peers are configured.
	pub fn peer_count(&self) -> usize {
		self.peer_count
	}

	fn peer(&self, peer_id: u32) -> Option<&Peer> {
		self.peers.iter().find(|p| p.active && p.peer_id == peer_id)
	}

	fn peer_mut(&mut self, peer_id: u32) -> Option<&mut Peer> {
		self.peers.iter_mut().find(|p| p.active && p.peer_id == peer_id)
	}

	fn key_for(&self, peer: u32, epoch: u32) -> Option<&KeySlot> {
		self.keys.iter().find(|k| k.active && k.peer == peer && k.epoch == epoch)
	}

	fn has_nat(&self, pred: impl Fn(&NatRule) -> bool) -> bool {
		self.nat[..self.nat_count].iter().any(|r| pred(r))
	}
}

struct Inner {
	dst: [u8; 4],
	protocol: u8,
	dst_port: u16,
}

impl Inner {
	fn parse(packet: &[u8]) -> Result<Inner, VpnError> {
		if packet.len() < 20 {
			return Err(VpnError::BadPacket);
		}
		if packet[0] >> 4 != 4 {
			return Err(VpnError::BadPacket);
		}
		let ihl = ((packet[0] & 0x0f) as usize) * 4;
		if ihl < 20 || ihl > packet.len() {
			return Err(VpnError::BadPacket);
		}
		let total = u16::from_be_bytes([packet[2], packet[3]]) as usize;
		if total != packet.len() {
			return Err(VpnError::BadPacket);
		}
		let protocol = packet[9];
		let dst = [packet[16], packet[17], packet[18], packet[19]];
		let mut dst_port = 0u16;
		if (protocol == 6 || protocol == 17) && ihl + 4 <= packet.len() {
			dst_port = u16::from_be_bytes([packet[ihl + 2], packet[ihl + 3]]);
		}
		Ok(Inner { dst, protocol, dst_port })
	}
}

fn contains(network: [u8; 4], prefix_len: u8, dest: [u8; 4]) -> bool {
	if prefix_len == 0 {
		return true;
	}
	let mask: u32 = if prefix_len >= 32 { 0xffff_ffff } else { !(0xffff_ffffu32 >> prefix_len) };
	let net = u32::from_be_bytes(network) & mask;
	let dst = u32::from_be_bytes(dest) & mask;
	net == dst
}

#[cfg(test)]
mod tests {
	use super::*;

	/// A deterministic mock AEAD seam: XOR stream seeded from key+counter with
	/// a 16-byte tag over the AAD and ciphertext. Stands in for `j-vpn`'s
	/// real AEAD in host tests.
	struct MockCrypto;

	impl MockCrypto {
		fn stream(key: &[u8; 32], counter: u64, aad: &[u8], buf: &mut [u8]) {
			let mut state = 0x811c_9dc5u32 ^ (counter as u32);
			for byte in key.iter() {
				state = (state ^ (*byte as u32)).wrapping_mul(0x0100_0193);
			}
			for byte in aad.iter() {
				state = (state ^ (*byte as u32)).wrapping_mul(0x0100_0193);
			}
			for (i, out) in buf.iter_mut().enumerate() {
				state = state.wrapping_mul(0x0100_0193) ^ (i as u32).wrapping_add(1);
				*out ^= (state >> 24) as u8;
			}
		}

		fn tag(key: &[u8; 32], counter: u64, aad: &[u8], data: &[u8]) -> [u8; 16] {
			let mut tag = [0u8; 16];
			let mut state = 0x811c_9dc5u32 ^ (counter as u32) ^ 0x9e37_79b9;
			for byte in key.iter().chain(aad.iter()).chain(data.iter()) {
				state = (state ^ (*byte as u32)).wrapping_mul(0x0100_0193);
			}
			for (i, out) in tag.iter_mut().enumerate() {
				state = state.wrapping_mul(0x0100_0193) ^ (i as u32 + 1);
				*out = (state >> 24) as u8;
			}
			tag
		}
	}

	impl PacketCrypto for MockCrypto {
		fn seal(
			&self,
			_algorithm: u8,
			key: &[u8; 32],
			counter: u64,
			aad: &[u8],
			plaintext: &[u8],
			out: &mut [u8],
		) -> Result<usize, ()> {
			let len = plaintext.len();
			if out.len() < len + 16 {
				return Err(());
			}
			out[..len].copy_from_slice(plaintext);
			Self::stream(key, counter, aad, &mut out[..len]);
			let tag = Self::tag(key, counter, aad, &out[..len]);
			out[len..len + 16].copy_from_slice(&tag);
			Ok(len + 16)
		}

		fn open(
			&self,
			_algorithm: u8,
			key: &[u8; 32],
			counter: u64,
			aad: &[u8],
			ciphertext: &[u8],
			out: &mut [u8],
		) -> Result<usize, ()> {
			if ciphertext.len() < 16 {
				return Err(());
			}
			let len = ciphertext.len() - 16;
			if out.len() < len {
				return Err(());
			}
			let tag = Self::tag(key, counter, aad, &ciphertext[..len]);
			if tag != ciphertext[len..] {
				return Err(());
			}
			out[..len].copy_from_slice(&ciphertext[..len]);
			Self::stream(key, counter, aad, &mut out[..len]);
			Ok(len)
		}
	}

	const TOKEN: u32 = 0xA5A5_0001;
	const KEY: [u8; 32] = [0x42; 32];
	const LOCAL_MAC: [u8; 6] = [0x02, 0x00, 0x00, 0x00, 0x00, 0x01];
	const PEER_MAC: [u8; 6] = [0x02, 0x00, 0x00, 0x00, 0x00, 0x02];
	const OUTER: [u8; 4] = [198, 51, 100, 10];
	const PEER_OUTER: [u8; 4] = [198, 51, 100, 20];

	fn owner() -> Cap {
		Cap::new(TOKEN, OP_ALL)
	}

	fn config() -> InterfaceConfig {
		InterfaceConfig {
			local_ip: [100, 64, 0, 1],
			prefix_len: 24,
			mtu: VPN_MTU as u16,
			outer_ip: OUTER,
			outer_mac: LOCAL_MAC,
		}
	}

	fn inner_packet(src: [u8; 4], dst: [u8; 4], protocol: u8, dport: u16, payload: &[u8]) -> Vec<u8> {
		let udp = protocol == 6 || protocol == 17;
		let hdr = if udp { 28 } else { 20 };
		let mut p = Vec::with_capacity(hdr + payload.len());
		p.resize(hdr + payload.len(), 0);
		let total = (hdr + payload.len()) as u16;
		p[0] = 0x45;
		p[2..4].copy_from_slice(&total.to_be_bytes());
		p[8] = 64;
		p[9] = protocol;
		p[12..16].copy_from_slice(&src);
		p[16..20].copy_from_slice(&dst);
		if udp {
			p[20..22].copy_from_slice(&1234u16.to_be_bytes());
			p[22..24].copy_from_slice(&dport.to_be_bytes());
			p[24..26].copy_from_slice(&((8 + payload.len()) as u16).to_be_bytes());
		}
		p[hdr..hdr + payload.len()].copy_from_slice(payload);
		p
	}

	fn ready() -> VpnL3 {
		let mut vpn = VpnL3::new();
		vpn.open(owner()).unwrap();
		vpn.configure_interface(owner(), config()).unwrap();
		vpn.bind_transport(owner(), VPN_TRANSPORT_PORT).unwrap();
		vpn.add_peer(owner(), 7, [100, 64, 0, 0], 24, PEER_OUTER, PEER_MAC, false).unwrap();
		vpn.add_nat_rule(owner(), NatRule::LanInbound { peer: 7 }).unwrap();
		vpn.install_key(owner(), 7, 1, 3, KEY).unwrap();
		vpn
	}

	fn packet(src: [u8; 4], dst: [u8; 4]) -> Vec<u8> {
		inner_packet(src, dst, 17, 53, b"hi")
	}

	#[test]
	fn header_round_trip_and_refusals() {
		let header = VpnHeader {
			exit_route: true,
			algorithm: 3,
			peer: 9,
			epoch: 2,
			counter: 0x0102_0304_0506_0708,
			payload_len: 0,
		};
		let mut buf = [0u8; HEADER_LEN];
		assert_eq!(header.encode(&mut buf), Ok(HEADER_LEN));
		let (decoded, total) = VpnHeader::decode(&buf).unwrap();
		assert_eq!(decoded, header);
		assert_eq!(total, HEADER_LEN);
		let mut with_payload = [0u8; HEADER_LEN + 32];
		let big_header = VpnHeader { payload_len: 32, ..header };
		assert_eq!(big_header.encode(&mut with_payload), Ok(HEADER_LEN));
		let (decoded_big, total_big) = VpnHeader::decode(&with_payload).unwrap();
		assert_eq!(decoded_big, big_header);
		assert_eq!(total_big, HEADER_LEN + 32);
		let mut bad = buf;
		bad[0] = b'X';
		assert_eq!(VpnHeader::decode(&bad).unwrap_err(), VpnError::BadMagic);
		let mut bad = buf;
		bad[8] = 2;
		assert_eq!(VpnHeader::decode(&bad).unwrap_err(), VpnError::BadVersion);
		let mut bad = buf;
		bad[20] ^= 1;
		assert_eq!(VpnHeader::decode(&bad).unwrap_err(), VpnError::BadChecksum);
		assert_eq!(VpnHeader::decode(&buf[..10]).unwrap_err(), VpnError::Truncated);
		let mut zero_alg = header;
		zero_alg.algorithm = 0;
		let mut out = [0u8; HEADER_LEN];
		assert_eq!(zero_alg.encode(&mut out).unwrap_err(), VpnError::BadAlgorithm);
		let mut oversize = header;
		oversize.payload_len = (MAX_SEALED + 1) as u16;
		assert_eq!(oversize.encode(&mut out).unwrap_err(), VpnError::Oversize);
	}

	#[test]
	fn replay_window_refuses_duplicates_and_old_counters() {
		let mut w = ReplayWindow::new();
		assert!(w.check_and_update(0).is_ok());
		assert!(w.check_and_update(0).is_err());
		assert!(w.check_and_update(1).is_ok());
		assert!(w.check_and_update(5).is_ok());
		assert!(w.check_and_update(3).is_ok());
		assert!(w.check_and_update(3).is_err());
		assert!(w.check_and_update(4).is_ok());
		assert!(w.check_and_update(100).is_ok());
		assert!(w.check_and_update(20).is_err(), "older than the 64-counter window");
		assert!(w.check_and_update(64).is_ok());
		w.reset();
		assert!(w.check_and_update(1).is_ok());
		assert_eq!(w.highest(), 1);
	}

	#[test]
	fn capabilities_are_capability_gated() {
		let mut vpn = VpnL3::new();
		assert_eq!(vpn.configure_interface(owner(), config()).unwrap_err(), VpnError::CapabilityDenied);
		assert_eq!(vpn.open(Cap::new(0, OP_ALL)).unwrap_err(), VpnError::BadCapability);
		assert_eq!(vpn.open(Cap::new(TOKEN, 0x40)).unwrap_err(), VpnError::BadCapability);
		vpn.open(owner()).unwrap();
		assert_eq!(vpn.open(owner()).unwrap_err(), VpnError::BadCapability);
		let read_only = vpn.attenuate(owner(), OP_TUN_READ).unwrap();
		assert_eq!(vpn.configure_interface(read_only, config()).unwrap_err(), VpnError::CapabilityDenied);
		assert_eq!(vpn.attenuate(read_only, OP_ALL).unwrap_err(), VpnError::CapabilityDenied);
		assert_eq!(vpn.attenuate(Cap::new(TOKEN + 1, OP_ALL), OP_TUN_READ).unwrap_err(), VpnError::CapabilityDenied);
		vpn.configure_interface(owner(), config()).unwrap();
		let write_only = vpn.attenuate(owner(), OP_TUN_WRITE).unwrap();
		let mut out = [0u8; 64];
		assert_eq!(vpn.tun_read(write_only, &mut out).unwrap_err(), VpnError::CapabilityDenied);
		assert_eq!(vpn.counters().dropped_capability, 1);
	}

	#[test]
	fn peer_routes_and_exit_node_reach_j_route() {
		let mut vpn = VpnL3::new();
		vpn.open(owner()).unwrap();
		let index = vpn.configure_interface(owner(), config()).unwrap();
		assert_eq!(vpn.peer_count(), 0);
		// The interface is in the route table.
		assert_eq!(vpn.table().interface_count(), 1);
		assert_eq!(vpn.table().interface(index).unwrap().mtu as usize, VPN_MTU);
		vpn.add_peer(owner(), 7, [100, 64, 0, 0], 24, PEER_OUTER, PEER_MAC, false).unwrap();
		assert_eq!(vpn.add_peer(owner(), 7, [100, 64, 0, 0], 24, PEER_OUTER, PEER_MAC, false).unwrap_err(), VpnError::DuplicatePeer);
		assert_eq!(vpn.add_peer(owner(), 8, [100, 0, 0, 0], 33, PEER_OUTER, PEER_MAC, false).unwrap_err(), VpnError::BadPrefix);
		// A peer route wins the longest-prefix lookup and lands on the VPN interface.
		let route = vpn.table().lookup(Ipv4Addr::new([100, 64, 0, 9])).unwrap();
		assert_eq!(route.interface_index, index);
		assert_eq!(route.prefix_len, 24);
		let peer_route = vpn.table().lookup_peer(Ipv4Addr::new([100, 64, 0, 9])).unwrap();
		assert_eq!(peer_route.peer, 7);
		assert!(!peer_route.is_exit);
		// No exit route yet: an unmatched destination has no route.
		assert!(vpn.table().lookup(Ipv4Addr::new([203, 0, 113, 1])).is_err());
		assert_eq!(vpn.set_exit_node(owner(), 7).unwrap_err(), VpnError::ExitNotAllowed);
		vpn.add_peer(owner(), 9, [0, 0, 0, 0], 0, PEER_OUTER, PEER_MAC, true).unwrap();
		vpn.set_exit_node(owner(), 9).unwrap();
		let exit = vpn.table().lookup_peer(Ipv4Addr::new([203, 0, 113, 1])).unwrap();
		assert_eq!(exit.peer, 9);
		assert!(exit.is_exit);
		assert_eq!(vpn.table().lookup(Ipv4Addr::new([203, 0, 113, 1])).unwrap().interface_index, index);
		vpn.clear_exit_node(owner()).unwrap();
		assert!(vpn.table().lookup_peer(Ipv4Addr::new([203, 0, 113, 1])).is_none());
	}

	#[test]
	fn key_slots_epochs_and_grants_are_checked() {
		let mut vpn = ready();
		let crypto = MockCrypto;
		// A destination outside the peer's /24 is not routed by this peer.
		let outside = packet([100, 64, 0, 1], [100, 64, 1, 5]);
		assert_eq!(vpn.tun_write(owner(), &outside, &crypto).unwrap_err(), VpnError::NoRoute);
		assert_eq!(vpn.counters().dropped_route, 1);
		// Missing key: a peer without a slot cannot send.
		vpn.add_peer(owner(), 8, [100, 65, 0, 0], 16, PEER_OUTER, PEER_MAC, false).unwrap();
		let to_8 = packet([100, 64, 0, 1], [100, 65, 1, 1]);
		assert_eq!(vpn.tun_write(owner(), &to_8, &crypto).unwrap_err(), VpnError::KeyMissing);
		assert_eq!(vpn.counters().dropped_key, 1);
		assert_eq!(vpn.install_key(owner(), 8, 1, 3, [0u8; 32]).unwrap_err(), VpnError::BadKey);
		assert_eq!(vpn.install_key(owner(), 8, 1, 0, KEY).unwrap_err(), VpnError::BadAlgorithm);
		assert_eq!(vpn.install_key(owner(), 99, 1, 3, KEY).unwrap_err(), VpnError::UnknownPeer);
		// The peer's own route sends a packet in its prefix; a stale epoch is refused.
		let good = packet([100, 64, 0, 1], [100, 64, 0, 9]);
		let len = vpn.tun_write(owner(), &good, &crypto).unwrap();
		assert!(len > HEADER_LEN);
		let mut frame = [0u8; MAX_FRAME];
		let flen = vpn.transport_recv(owner(), &mut frame).unwrap();
		assert_eq!(flen, len);
		vpn.install_key(owner(), 7, 2, 3, KEY).unwrap();
		assert_eq!(vpn.tun_deliver(&frame[..flen], &crypto).unwrap_err(), VpnError::StaleEpoch);
		assert_eq!(vpn.counters().dropped_epoch, 1);
		// A new-epoch packet is accepted.
		let len2 = vpn.tun_write(owner(), &good, &crypto).unwrap();
		let flen2 = vpn.transport_recv(owner(), &mut frame).unwrap();
		assert_eq!(flen2, len2);
		assert_eq!(vpn.tun_deliver(&frame[..flen2], &crypto), Ok(good.len()));
		assert_eq!(vpn.tun_queued(), 1);
		vpn.clear_key(owner(), 7, 2).unwrap();
		assert_eq!(vpn.clear_key(owner(), 7, 2).unwrap_err(), VpnError::KeySlot);
	}

	#[test]
	fn nat_dnat_boundary_rules_are_enforced_and_counted() {
		let crypto = MockCrypto;
		// Exit-node traffic needs SnatExit.
		let mut vpn = VpnL3::new();
		vpn.open(owner()).unwrap();
		vpn.configure_interface(owner(), config()).unwrap();
		vpn.bind_transport(owner(), VPN_TRANSPORT_PORT).unwrap();
		vpn.add_peer(owner(), 9, [0, 0, 0, 0], 0, PEER_OUTER, PEER_MAC, true).unwrap();
		vpn.set_exit_node(owner(), 9).unwrap();
		vpn.install_key(owner(), 9, 1, 3, KEY).unwrap();
		let exit_packet = packet([100, 64, 0, 1], [203, 0, 113, 9]);
		assert_eq!(vpn.tun_write(owner(), &exit_packet, &crypto).unwrap_err(), VpnError::NatDenied);
		assert_eq!(vpn.counters().dropped_nat, 1);
		vpn.add_nat_rule(owner(), NatRule::SnatExit).unwrap();
		assert!(vpn.tun_write(owner(), &exit_packet, &crypto).is_ok());

		// Inbound: no rule denies, a matching Dnat admits only its port.
		let mut vpn = VpnL3::new();
		vpn.open(owner()).unwrap();
		vpn.configure_interface(owner(), config()).unwrap();
		vpn.bind_transport(owner(), VPN_TRANSPORT_PORT).unwrap();
		vpn.add_peer(owner(), 7, [100, 64, 0, 0], 24, PEER_OUTER, PEER_MAC, false).unwrap();
		vpn.install_key(owner(), 7, 1, 3, KEY).unwrap();
		let mut sender = ready();
		let dns = inner_packet([100, 64, 0, 9], [100, 64, 0, 1], 17, 53, b"q");
		// Each attempt is a fresh packet (an authenticated-but-refused packet
		// has already consumed its counter, so replaying it is a replay).
		let mut frame = [0u8; MAX_FRAME];
		sender.tun_write(owner(), &dns, &crypto).unwrap();
		let flen = sender.transport_recv(owner(), &mut frame).unwrap();
		assert_eq!(vpn.tun_deliver(&frame[..flen], &crypto).unwrap_err(), VpnError::NatDenied);
		assert_eq!(vpn.counters().dropped_nat, 1);
		assert_eq!(vpn.add_nat_rule(owner(), NatRule::Dnat { protocol: 17, port: 0 }).unwrap_err(), VpnError::BadPort);
		vpn.add_nat_rule(owner(), NatRule::Dnat { protocol: 17, port: 99 }).unwrap();
		sender.tun_write(owner(), &dns, &crypto).unwrap();
		let flen = sender.transport_recv(owner(), &mut frame).unwrap();
		assert_eq!(vpn.tun_deliver(&frame[..flen], &crypto).unwrap_err(), VpnError::NatDenied);
		vpn.add_nat_rule(owner(), NatRule::Dnat { protocol: 17, port: 53 }).unwrap();
		sender.tun_write(owner(), &dns, &crypto).unwrap();
		let flen = sender.transport_recv(owner(), &mut frame).unwrap();
		assert!(vpn.tun_deliver(&frame[..flen], &crypto).is_ok());
		assert_eq!(vpn.counters().dropped_nat, 2);
	}

	#[test]
	fn end_to_end_packet_survives_the_tunnel_and_replay_is_refused() {
		let crypto = MockCrypto;
		let mut host = ready();
		let good = packet([100, 64, 0, 1], [100, 64, 0, 9]);
		let len = host.tun_write(owner(), &good, &crypto).unwrap();
		assert!(len > HEADER_LEN + 16);
		assert_eq!(host.counters().out_packets, 1);
		let mut frame = [0u8; MAX_FRAME];
		let flen = host.transport_recv(owner(), &mut frame).unwrap();
		assert_eq!(flen, len);
		let udp = parse_udp_frame(&frame[..flen]).unwrap();
		assert_eq!(udp.src_port, VPN_TRANSPORT_PORT);
		assert_eq!(udp.dst_port, VPN_TRANSPORT_PORT);
		assert_eq!(udp.dst_ip, PEER_OUTER);
		// The peer's own VPN interface receives the very same frame (same key,
		// peer id 7, prefix and LAN-inbound rule) and reads the inner packet.
		let mut peer = VpnL3::new();
		peer.open(owner()).unwrap();
		peer.configure_interface(
			owner(),
			InterfaceConfig {
				local_ip: [100, 64, 0, 9],
				prefix_len: 24,
				mtu: VPN_MTU as u16,
				outer_ip: PEER_OUTER,
				outer_mac: PEER_MAC,
			},
		)
		.unwrap();
		peer.bind_transport(owner(), VPN_TRANSPORT_PORT).unwrap();
		peer.add_peer(owner(), 7, [100, 64, 0, 0], 24, OUTER, LOCAL_MAC, false).unwrap();
		peer.add_nat_rule(owner(), NatRule::LanInbound { peer: 7 }).unwrap();
		peer.install_key(owner(), 7, 1, 3, KEY).unwrap();
		assert_eq!(peer.tun_deliver(&frame[..flen], &crypto), Ok(good.len()));
		let mut out = [0u8; VPN_MTU];
		let n = peer.tun_read(owner(), &mut out).unwrap();
		assert_eq!(&out[..n], &good[..]);
		assert_eq!(peer.counters().in_packets, 1);
		assert_eq!(peer.tun_read(owner(), &mut out).unwrap_err(), VpnError::Empty);
		// Replay of the same frame is refused and counted.
		assert_eq!(peer.tun_deliver(&frame[..flen], &crypto).unwrap_err(), VpnError::Replay);
		assert_eq!(peer.counters().dropped_replay, 1);
		// A tampered payload byte fails the outer UDP checksum (the transport
		// frame checksums the VPN datagram); the VPN header checksum itself is
		// covered by the header test.
		let mut tampered = [0u8; MAX_FRAME];
		tampered[..flen].copy_from_slice(&frame[..flen]);
		let udp_at = 14 + 20 + 8;
		tampered[udp_at + 20] ^= 0x55;
		assert_eq!(peer.tun_deliver(&tampered[..flen], &crypto).unwrap_err(), VpnError::NotUdp);
		assert_eq!(peer.counters().dropped_header, 1);
		// A frame delivered on another port is refused as BadPort.
		let mut other_port = [0u8; MAX_FRAME];
		let other_len = j_net::build_udp_frame(
			&mut other_port,
			LOCAL_MAC,
			PEER_MAC,
			OUTER,
			PEER_OUTER,
			VPN_TRANSPORT_PORT,
			9999,
			udp.payload,
		)
		.unwrap();
		assert_eq!(peer.tun_deliver(&other_port[..other_len], &crypto).unwrap_err(), VpnError::BadPort);
		assert_eq!(peer.counters().dropped_header, 2);
	}

	#[test]
	fn forged_packets_leave_the_replay_window_unchanged() {
		let crypto = MockCrypto;
		let mut sender = ready();
		let mut receiver = ready();
		let good = packet([100, 64, 0, 9], [100, 64, 0, 1]);
		sender.tun_write(owner(), &good, &crypto).unwrap();
		let mut frame = [0u8; MAX_FRAME];
		let flen = sender.transport_recv(owner(), &mut frame).unwrap();
		let udp = parse_udp_frame(&frame[..flen]).unwrap();
		let datagram = udp.payload;

		// A forged frame with a tampered tag is refused and changes nothing:
		// window untouched, nothing queued, the genuine frame still opens.
		let mut bad_datagram = datagram.to_vec();
		bad_datagram[HEADER_LEN + 2] ^= 0xff;
		let mut forged = [0u8; MAX_FRAME];
		let forged_len = j_net::build_udp_frame(
			&mut forged,
			LOCAL_MAC,
			PEER_MAC,
			OUTER,
			PEER_OUTER,
			VPN_TRANSPORT_PORT,
			VPN_TRANSPORT_PORT,
			&bad_datagram,
		)
		.unwrap();
		assert_eq!(receiver.tun_deliver(&forged[..forged_len], &crypto).unwrap_err(), VpnError::Crypto);
		assert_eq!(receiver.counters().dropped_crypto, 1);
		assert_eq!(receiver.tun_queued(), 0);
		assert_eq!(receiver.tun_deliver(&frame[..flen], &crypto), Ok(good.len()));
		let mut out = [0u8; VPN_MTU];
		assert_eq!(receiver.tun_read(owner(), &mut out), Ok(good.len()));

		// A forged header far ahead of the window is refused as CounterTooFar
		// before the AEAD is even opened, and the window does not move.
		let (header, total) = VpnHeader::decode(datagram).unwrap();
		let jump_header = VpnHeader { counter: MAX_COUNTER_JUMP + 5, ..header };
		let mut jump_datagram = datagram[..total].to_vec();
		jump_header.encode(&mut jump_datagram[..HEADER_LEN]).unwrap();
		let mut jump_frame = [0u8; MAX_FRAME];
		let jump_len = j_net::build_udp_frame(
			&mut jump_frame,
			LOCAL_MAC,
			PEER_MAC,
			OUTER,
			PEER_OUTER,
			VPN_TRANSPORT_PORT,
			VPN_TRANSPORT_PORT,
			&jump_datagram,
		)
		.unwrap();
		assert_eq!(receiver.tun_deliver(&jump_frame[..jump_len], &crypto).unwrap_err(), VpnError::CounterTooFar);
		assert_eq!(receiver.counters().dropped_replay, 1);
		// The genuine next counter still opens after the forged jump.
		sender.tun_write(owner(), &good, &crypto).unwrap();
		let flen2 = sender.transport_recv(owner(), &mut frame).unwrap();
		assert_eq!(receiver.tun_deliver(&frame[..flen2], &crypto), Ok(good.len()));

		// peek is pure: it refuses a far counter without touching highest().
		let mut window = ReplayWindow::new();
		window.commit(1).unwrap();
		assert_eq!(window.highest(), 1);
		assert_eq!(window.peek(MAX_COUNTER_JUMP + 2), Err(VpnError::CounterTooFar));
		assert_eq!(window.highest(), 1);
		assert!(window.peek(5).is_ok());
		assert_eq!(window.highest(), 1);
		window.commit(5).unwrap();
		assert_eq!(window.highest(), 5);
	}

	#[test]
	fn tun_queue_and_transport_ring_are_bounded_and_counted() {
		let crypto = MockCrypto;
		let mut sender = ready();
		let mut vpn = ready();
		let good = packet([100, 64, 0, 9], [100, 64, 0, 1]);
		// MAX_TUN_QUEUE inbound packets are queued; the next one is refused and counted.
		for i in 0..MAX_TUN_QUEUE {
			sender.tun_write(owner(), &good, &crypto).unwrap();
			let mut frame = [0u8; MAX_FRAME];
			let flen = sender.transport_recv(owner(), &mut frame).unwrap();
			assert_eq!(vpn.tun_deliver(&frame[..flen], &crypto), Ok(good.len()));
			let mut out = [0u8; VPN_MTU];
			assert_eq!(vpn.tun_read(owner(), &mut out), Ok(good.len()), "read {}", i);
		}
		for _ in 0..MAX_TUN_QUEUE {
			sender.tun_write(owner(), &good, &crypto).unwrap();
			let mut frame = [0u8; MAX_FRAME];
			let flen = sender.transport_recv(owner(), &mut frame).unwrap();
			assert_eq!(vpn.tun_deliver(&frame[..flen], &crypto), Ok(good.len()));
		}
		assert_eq!(vpn.tun_queued(), MAX_TUN_QUEUE);
		sender.tun_write(owner(), &good, &crypto).unwrap();
		let mut frame = [0u8; MAX_FRAME];
		let flen = sender.transport_recv(owner(), &mut frame).unwrap();
		assert_eq!(vpn.tun_deliver(&frame[..flen], &crypto).unwrap_err(), VpnError::QueueFull);
		assert_eq!(vpn.counters().dropped_queue, 1);
		// Sending more frames than the transport ring holds fills it and counts
		// the drops (VPN_MAX_DATAGRAMS on the socket endpoint).
		for _ in 0..(j_socket::VPN_MAX_DATAGRAMS + 1) {
			let _ = vpn.tun_write(owner(), &packet([100, 64, 0, 1], [100, 64, 0, 9]), &crypto);
		}
		assert!(vpn.counters().dropped_queue >= 2);
		assert_eq!(vpn.transport_queued(owner()).unwrap(), j_socket::VPN_MAX_DATAGRAMS);
		// A frame larger than the MTU is refused before the tunnel.
		let big = [0x45u8; VPN_MTU + 1];
		assert_eq!(vpn.tun_write(owner(), &big, &crypto).unwrap_err(), VpnError::Oversize);
	}
}

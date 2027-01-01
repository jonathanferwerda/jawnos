//! J routing helpers (`docs/j-kernel.md` parallel slice 4c).
//!
//! No_std, no-dependency and allocation-free over caller buffers:
//!
//! - ARP packet encode/decode (Ethernet hardware type 1, IPv4 protocol
//!   0x0800, hlen 6, plen 4, op request/reply, sender/target MAC+IP) plus the
//!   14-byte Ethernet header build/parse helpers (ethertype 0x0806 for ARP).
//!   Every malformed packet is refused with a bounded [`RouteError`].
//! - [`ArpCache`]: a bounded cache (`MAX_ENTRIES` 64) with insert/update,
//!   lookup by IP, touch on use, expiry by `now_ms`, a pending-request list for
//!   unresolved next hops, deterministic iteration and a full-table refusal.
//! - [`RouteTable`]: bounded interfaces (IP, prefix length, MTU), a default
//!   gateway, and a longest-prefix-match lookup returning the next hop and the
//!   outgoing interface (on-link or via the gateway), with `NoRoute`,
//!   `NoInterface`, `InvalidPrefix` and `Full` refusals.
#![cfg_attr(not(test), no_std)]

/// Ethernet header length in bytes.
pub const ETH_HEADER_LEN: usize = 14;
/// ARP packet length in bytes for Ethernet/IPv4.
pub const ARP_PACKET_LEN: usize = 28;
/// Ethernet frame header plus ARP payload.
pub const ARP_FRAME_LEN: usize = ETH_HEADER_LEN + ARP_PACKET_LEN;

/// Ethertype for IPv4.
pub const ETHERTYPE_IPV4: u16 = 0x0800;
/// Ethertype for ARP.
pub const ETHERTYPE_ARP: u16 = 0x0806;

/// ARP hardware type for Ethernet.
pub const ARP_HTYPE_ETHERNET: u16 = 1;
/// ARP protocol type for IPv4.
pub const ARP_PTYPE_IPV4: u16 = 0x0800;
/// ARP hardware address length for Ethernet.
pub const ARP_HLEN_ETHERNET: u8 = 6;
/// ARP protocol address length for IPv4.
pub const ARP_PLEN_IPV4: u8 = 4;
/// ARP operation: request.
pub const ARP_OP_REQUEST: u16 = 1;
/// ARP operation: reply.
pub const ARP_OP_REPLY: u16 = 2;

/// Maximum entries in the ARP cache.
pub const MAX_ENTRIES: usize = 64;
/// Maximum pending ARP requests.
pub const MAX_PENDING: usize = 64;
/// Default ARP entry lifetime in milliseconds.
pub const DEFAULT_ARP_TTL_MS: u64 = 60_000;
/// Maximum interfaces in a route table.
pub const MAX_INTERFACES: usize = 8;
pub const MAX_PEER_ROUTES: usize = 16;

/// Bounded routing/ARP error.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum RouteError {
	/// A buffer is shorter than the structure it must hold.
	Truncated,
	/// A hardware type, protocol type, address length or ethertype is wrong.
	WrongType,
	/// An ARP operation is not request or reply.
	UnsupportedOp,
	/// A length or MTU is zero or out of range.
	BadLength,
	/// An address is zero where a real address is required.
	ZeroSender,
	/// An IP address is invalid (for example zero gateway or interface).
	InvalidAddress,
	/// A prefix length is over 32.
	InvalidPrefix,
	/// A bounded list is full.
	Full,
	/// No interface matches.
	NoInterface,
	/// No route matches and no default gateway is set.
	NoRoute,
	/// A per-peer route already exists for that peer.
	DuplicatePeer,
}

/// A 48-bit Ethernet MAC address.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct MacAddr {
	octets: [u8; 6],
}

impl MacAddr {
	/// The all-zero MAC address.
	pub const ZERO: MacAddr = MacAddr { octets: [ 0; 6 ] };
	/// The broadcast MAC address.
	pub const BROADCAST: MacAddr = MacAddr { octets: [ 0xff; 6 ] };

	/// Build a MAC address from six bytes.
	pub const fn new(octets: [u8; 6]) -> MacAddr {
		MacAddr { octets }
	}

	/// The six address bytes.
	pub fn octets(&self) -> [u8; 6] {
		self.octets
	}

	/// Whether this is the all-zero address.
	pub fn is_zero(&self) -> bool {
		self.octets == [ 0; 6 ]
	}

	/// Whether this is the broadcast address.
	pub fn is_broadcast(&self) -> bool {
		self.octets == [ 0xff; 6 ]
	}
}

/// An IPv4 address in network byte order bytes.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct Ipv4Addr {
	octets: [u8; 4],
}

impl Ipv4Addr {
	/// The 0.0.0.0 address.
	pub const ZERO: Ipv4Addr = Ipv4Addr { octets: [ 0; 4 ] };
	/// The 255.255.255.255 broadcast address.
	pub const BROADCAST: Ipv4Addr = Ipv4Addr { octets: [ 255; 4 ] };

	/// Build an IPv4 address from four bytes.
	pub const fn new(octets: [u8; 4]) -> Ipv4Addr {
		Ipv4Addr { octets }
	}

	/// The four address bytes.
	pub fn octets(&self) -> [u8; 4] {
		self.octets
	}

	/// The address as a big-endian 32-bit integer.
	pub fn to_u32(&self) -> u32 {
		u32::from_be_bytes(self.octets)
	}

	/// Build an address from a big-endian 32-bit integer.
	pub fn from_u32(value: u32) -> Ipv4Addr {
		Ipv4Addr { octets: value.to_be_bytes() }
	}

	/// Whether this is 0.0.0.0.
	pub fn is_zero(&self) -> bool {
		self.octets == [ 0; 4 ]
	}

	/// Whether this is the limited broadcast address.
	pub fn is_broadcast(&self) -> bool {
		self.octets == [ 255; 4 ]
	}
}

fn be16(bytes: &[u8], at: usize) -> u16 {
	u16::from_be_bytes([ bytes[at], bytes[at + 1] ])
}

fn read_mac(bytes: &[u8], at: usize) -> MacAddr {
	MacAddr::new([ bytes[at], bytes[at + 1], bytes[at + 2], bytes[at + 3], bytes[at + 4], bytes[at + 5] ])
}

fn read_ip(bytes: &[u8], at: usize) -> Ipv4Addr {
	Ipv4Addr::new([ bytes[at], bytes[at + 1], bytes[at + 2], bytes[at + 3] ])
}

/// One decoded/encoded ARP packet (Ethernet + IPv4).
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct ArpPacket {
	/// Hardware type (must be 1, Ethernet).
	pub htype: u16,
	/// Protocol type (must be 0x0800, IPv4).
	pub ptype: u16,
	/// Hardware address length (must be 6).
	pub hlen: u8,
	/// Protocol address length (must be 4).
	pub plen: u8,
	/// Operation: 1 request, 2 reply.
	pub op: u16,
	/// Sender hardware address.
	pub sender_mac: MacAddr,
	/// Sender protocol (IPv4) address.
	pub sender_ip: Ipv4Addr,
	/// Target hardware address.
	pub target_mac: MacAddr,
	/// Target protocol (IPv4) address.
	pub target_ip: Ipv4Addr,
}

impl ArpPacket {
	/// An ARP request from `sender` for `target_ip`.
	pub fn request(sender_mac: MacAddr, sender_ip: Ipv4Addr, target_ip: Ipv4Addr) -> ArpPacket {
		ArpPacket {
			htype: ARP_HTYPE_ETHERNET,
			ptype: ARP_PTYPE_IPV4,
			hlen: ARP_HLEN_ETHERNET,
			plen: ARP_PLEN_IPV4,
			op: ARP_OP_REQUEST,
			sender_mac,
			sender_ip,
			target_mac: MacAddr::ZERO,
			target_ip,
		}
	}

	/// An ARP reply from `sender` to `target`.
	pub fn reply(sender_mac: MacAddr, sender_ip: Ipv4Addr, target_mac: MacAddr, target_ip: Ipv4Addr) -> ArpPacket {
		ArpPacket {
			htype: ARP_HTYPE_ETHERNET,
			ptype: ARP_PTYPE_IPV4,
			hlen: ARP_HLEN_ETHERNET,
			plen: ARP_PLEN_IPV4,
			op: ARP_OP_REPLY,
			sender_mac,
			sender_ip,
			target_mac,
			target_ip,
		}
	}

	/// Validate the packet fields: Ethernet/IPv4, a request or reply, a real
	/// (non-zero) sender IP.
	pub fn validate(&self) -> Result<(), RouteError> {
		if self.htype != ARP_HTYPE_ETHERNET
			|| self.ptype != ARP_PTYPE_IPV4
			|| self.hlen != ARP_HLEN_ETHERNET
			|| self.plen != ARP_PLEN_IPV4
		{
			return Err(RouteError::WrongType);
		}
		if self.op != ARP_OP_REQUEST && self.op != ARP_OP_REPLY {
			return Err(RouteError::UnsupportedOp);
		}
		if self.sender_ip.is_zero() {
			return Err(RouteError::ZeroSender);
		}
		Ok(())
	}
}

/// Decode an ARP packet from `bytes` (at least 28 bytes).
pub fn decode_arp(bytes: &[u8]) -> Result<ArpPacket, RouteError> {
	if bytes.len() < ARP_PACKET_LEN {
		return Err(RouteError::Truncated);
	}
	let packet = ArpPacket {
		htype: be16(bytes, 0),
		ptype: be16(bytes, 2),
		hlen: bytes[4],
		plen: bytes[5],
		op: be16(bytes, 6),
		sender_mac: read_mac(bytes, 8),
		sender_ip: read_ip(bytes, 14),
		target_mac: read_mac(bytes, 18),
		target_ip: read_ip(bytes, 24),
	};
	packet.validate()?;
	Ok(packet)
}

/// Encode an ARP packet into `out` (at least 28 bytes), answering its length.
pub fn encode_arp(packet: &ArpPacket, out: &mut [u8]) -> Result<usize, RouteError> {
	if out.len() < ARP_PACKET_LEN {
		return Err(RouteError::Truncated);
	}
	packet.validate()?;
	out[0..2].copy_from_slice(&packet.htype.to_be_bytes());
	out[2..4].copy_from_slice(&packet.ptype.to_be_bytes());
	out[4] = packet.hlen;
	out[5] = packet.plen;
	out[6..8].copy_from_slice(&packet.op.to_be_bytes());
	out[8..14].copy_from_slice(&packet.sender_mac.octets());
	out[14..18].copy_from_slice(&packet.sender_ip.octets());
	out[18..24].copy_from_slice(&packet.target_mac.octets());
	out[24..28].copy_from_slice(&packet.target_ip.octets());
	Ok(ARP_PACKET_LEN)
}

/// A parsed 14-byte Ethernet header.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct EthHeader {
	/// Destination MAC address.
	pub dst: MacAddr,
	/// Source MAC address.
	pub src: MacAddr,
	/// Ethertype in host byte order.
	pub ethertype: u16,
}

/// Parse a 14-byte Ethernet header.
pub fn parse_eth_header(bytes: &[u8]) -> Result<EthHeader, RouteError> {
	if bytes.len() < ETH_HEADER_LEN {
		return Err(RouteError::Truncated);
	}
	Ok(EthHeader { dst: read_mac(bytes, 0), src: read_mac(bytes, 6), ethertype: be16(bytes, 12) })
}

/// Encode a 14-byte Ethernet header into `out` (at least 14 bytes).
pub fn encode_eth_header(header: &EthHeader, out: &mut [u8]) -> Result<usize, RouteError> {
	if out.len() < ETH_HEADER_LEN {
		return Err(RouteError::Truncated);
	}
	out[0..6].copy_from_slice(&header.dst.octets());
	out[6..12].copy_from_slice(&header.src.octets());
	out[12..14].copy_from_slice(&header.ethertype.to_be_bytes());
	Ok(ETH_HEADER_LEN)
}

/// Build an Ethernet frame carrying an ARP packet (ethertype 0x0806).
pub fn build_arp_frame(
	eth_dst: MacAddr,
	eth_src: MacAddr,
	packet: &ArpPacket,
	out: &mut [u8],
) -> Result<usize, RouteError> {
	if out.len() < ARP_FRAME_LEN {
		return Err(RouteError::Truncated);
	}
	let header = EthHeader { dst: eth_dst, src: eth_src, ethertype: ETHERTYPE_ARP };
	encode_eth_header(&header, out)?;
	let written = encode_arp(packet, &mut out[ETH_HEADER_LEN..])?;
	Ok(ETH_HEADER_LEN + written)
}

/// Parse an Ethernet frame carrying an ARP packet; refuses a non-ARP ethertype.
pub fn parse_arp_frame(bytes: &[u8]) -> Result<(EthHeader, ArpPacket), RouteError> {
	if bytes.len() < ARP_FRAME_LEN {
		return Err(RouteError::Truncated);
	}
	let header = parse_eth_header(bytes)?;
	if header.ethertype != ETHERTYPE_ARP {
		return Err(RouteError::WrongType);
	}
	let packet = decode_arp(&bytes[ETH_HEADER_LEN..])?;
	Ok((header, packet))
}

/// One cached ARP mapping.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct ArpEntry {
	/// Resolved IP address.
	pub ip: Ipv4Addr,
	/// Resolved MAC address.
	pub mac: MacAddr,
	/// When the entry was last updated (ms).
	pub updated_ms: u64,
	/// Entry lifetime in milliseconds.
	pub ttl_ms: u64,
}

impl ArpEntry {
	const EMPTY: ArpEntry = ArpEntry { ip: Ipv4Addr::ZERO, mac: MacAddr::ZERO, updated_ms: 0, ttl_ms: 0 };

	fn is_expired(&self, now_ms: u64) -> bool {
		now_ms >= self.updated_ms.saturating_add(self.ttl_ms)
	}
}

/// One pending ARP request for an unresolved next hop.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct PendingRequest {
	/// The next-hop IP waiting for a reply.
	pub ip: Ipv4Addr,
	/// When the request was first queued.
	pub since_ms: u64,
}

impl PendingRequest {
	const EMPTY: PendingRequest = PendingRequest { ip: Ipv4Addr::ZERO, since_ms: 0 };
}

/// Bounded ARP cache.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct ArpCache {
	entries: [ArpEntry; MAX_ENTRIES],
	count: usize,
	pending: [PendingRequest; MAX_PENDING],
	pending_count: usize,
	default_ttl_ms: u64,
}

impl ArpCache {
	/// A cache with the default entry lifetime.
	pub fn new() -> ArpCache {
		ArpCache {
			entries: [ArpEntry::EMPTY; MAX_ENTRIES],
			count: 0,
			pending: [PendingRequest::EMPTY; MAX_PENDING],
			pending_count: 0,
			default_ttl_ms: DEFAULT_ARP_TTL_MS,
		}
	}

	/// A cache whose new entries live for `ttl_ms` milliseconds.
	pub fn with_ttl(ttl_ms: u64) -> ArpCache {
		let mut cache = ArpCache::new();
		cache.default_ttl_ms = ttl_ms;
		cache
	}

	/// Number of cached entries (including any not yet expired).
	pub fn len(&self) -> usize {
		self.count
	}

	/// Whether the cache holds no entries.
	pub fn is_empty(&self) -> bool {
		self.count == 0
	}

	/// Insert or update the mapping for `ip`.
	///
	/// An existing entry keeps its slot (deterministic order) and refreshes
	/// its timestamp; a new entry fills the next slot or is refused with
	/// [`RouteError::Full`] when the cache is full.
	pub fn insert(&mut self, ip: Ipv4Addr, mac: MacAddr, now_ms: u64) -> Result<(), RouteError> {
		if ip.is_zero() {
			return Err(RouteError::ZeroSender);
		}
		let mut i = 0;
		while i < self.count {
			if self.entries[i].ip == ip {
				self.entries[i].mac = mac;
				self.entries[i].updated_ms = now_ms;
				self.entries[i].ttl_ms = self.default_ttl_ms;
				return Ok(());
			}
			i += 1;
		}
		if self.count >= MAX_ENTRIES {
			return Err(RouteError::Full);
		}
		self.entries[self.count] = ArpEntry { ip, mac, updated_ms: now_ms, ttl_ms: self.default_ttl_ms };
		self.count += 1;
		Ok(())
	}

	fn position(&self, ip: Ipv4Addr) -> Option<usize> {
		let mut i = 0;
		while i < self.count {
			if self.entries[i].ip == ip {
				return Some(i);
			}
			i += 1;
		}
		None
	}

	fn remove_at(&mut self, index: usize) {
		let mut i = index;
		while i + 1 < self.count {
			self.entries[i] = self.entries[i + 1];
			i += 1;
		}
		self.count -= 1;
	}

	/// Look up `ip` without touching the entry.
	pub fn peek(&self, ip: Ipv4Addr, now_ms: u64) -> Option<MacAddr> {
		let pos = self.position(ip)?;
		let entry = self.entries[pos];
		if entry.is_expired(now_ms) {
			return None;
		}
		Some(entry.mac)
	}

	/// Look up `ip`, refreshing the entry's lifetime on a live hit and dropping
	/// it when it has expired.
	pub fn lookup(&mut self, ip: Ipv4Addr, now_ms: u64) -> Option<MacAddr> {
		let pos = self.position(ip)?;
		if self.entries[pos].is_expired(now_ms) {
			self.remove_at(pos);
			return None;
		}
		self.entries[pos].updated_ms = now_ms;
		Some(self.entries[pos].mac)
	}

	/// Refresh the lifetime of a live entry; false when absent or expired.
	pub fn touch(&mut self, ip: Ipv4Addr, now_ms: u64) -> bool {
		let pos = match self.position(ip) {
			Some(p) => p,
			None => return false,
		};
		if self.entries[pos].is_expired(now_ms) {
			self.remove_at(pos);
			return false;
		}
		self.entries[pos].updated_ms = now_ms;
		true
	}

	/// Drop every expired entry and answer how many were removed.
	pub fn expire(&mut self, now_ms: u64) -> usize {
		let mut removed = 0;
		let mut i = 0;
		while i < self.count {
			if self.entries[i].is_expired(now_ms) {
				self.remove_at(i);
				removed += 1;
			}
			else {
				i += 1;
			}
		}
		removed
	}

	/// Drop every entry.
	pub fn clear(&mut self) {
		self.count = 0;
	}

	/// Every live entry in deterministic insertion order.
	pub fn entries(&self) -> &[ArpEntry] {
		&self.entries[..self.count]
	}

	/// The IP of the entry at `index`, if any.
	pub fn entry_ip(&self, index: usize) -> Option<Ipv4Addr> {
		if index < self.count {
			Some(self.entries[index].ip)
		}
		else {
			None
		}
	}

	/// Queue a pending request for `ip` (a repeat keeps the first entry).
	pub fn pending_add(&mut self, ip: Ipv4Addr, now_ms: u64) -> Result<(), RouteError> {
		if ip.is_zero() {
			return Err(RouteError::ZeroSender);
		}
		let mut i = 0;
		while i < self.pending_count {
			if self.pending[i].ip == ip {
				return Ok(());
			}
			i += 1;
		}
		if self.pending_count >= MAX_PENDING {
			return Err(RouteError::Full);
		}
		self.pending[self.pending_count] = PendingRequest { ip, since_ms: now_ms };
		self.pending_count += 1;
		Ok(())
	}

	/// Remove a pending request; true when it was queued.
	pub fn pending_remove(&mut self, ip: Ipv4Addr) -> bool {
		let mut i = 0;
		while i < self.pending_count {
			if self.pending[i].ip == ip {
				let mut j = i;
				while j + 1 < self.pending_count {
					self.pending[j] = self.pending[j + 1];
					j += 1;
				}
				self.pending_count -= 1;
				return true;
			}
			i += 1;
		}
		false
	}

	/// Whether `ip` is waiting for an ARP reply.
	pub fn pending_contains(&self, ip: Ipv4Addr) -> bool {
		let mut i = 0;
		while i < self.pending_count {
			if self.pending[i].ip == ip {
				return true;
			}
			i += 1;
		}
		false
	}

	/// Number of queued pending requests.
	pub fn pending_len(&self) -> usize {
		self.pending_count
	}

	/// The pending requests in queue order.
	pub fn pending(&self) -> &[PendingRequest] {
		&self.pending[..self.pending_count]
	}
}

/// One numbered interface.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct Interface {
	/// Interface address.
	pub ip: Ipv4Addr,
	/// Subnet prefix length (0..=32).
	pub prefix_len: u8,
	/// Maximum transmission unit in bytes.
	pub mtu: u32,
}

impl Interface {
	const EMPTY: Interface = Interface { ip: Ipv4Addr::ZERO, prefix_len: 0, mtu: 0 };

	/// The subnet mask for this interface's prefix length.
	pub fn netmask(&self) -> u32 {
		if self.prefix_len == 0 {
			0
		}
		else if self.prefix_len >= 32 {
			0xffff_ffff
		}
		else {
			!(0xffff_ffffu32 >> self.prefix_len)
		}
	}

	/// Whether `dest` is inside this interface's subnet.
	pub fn contains(&self, dest: Ipv4Addr) -> bool {
		let mask = self.netmask();
		(self.ip.to_u32() & mask) == (dest.to_u32() & mask)
	}
}

/// A resolved next hop.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct Route {
	/// The next-hop IP to resolve (the destination itself when on-link, or the
	/// gateway).
	pub next_hop: Ipv4Addr,
	/// The outgoing interface index.
	pub interface_index: usize,
	/// Whether the destination is on-link (no gateway).
	pub on_link: bool,
	/// The matching prefix length (0 for the default gateway).
	pub prefix_len: u8,
}

impl Route {
	/// The address ARP should resolve for this route.
	pub fn arp_target(&self) -> Ipv4Addr {
		self.next_hop
	}
}

/// A per-peer VPN route: an inner prefix carried by a VPN interface
/// (`docs/home-vpn-engine.md` §8). The exit-node entry is the default route
/// (`prefix_len` 0, `is_exit` true) through that peer.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct PeerRoute {
	/// The peer id the route belongs to.
	pub peer: u32,
	/// The inner network address (zero for the exit node's default route).
	pub network: Ipv4Addr,
	/// The prefix length (0..=32; 0 for the exit node).
	pub prefix_len: u8,
	/// The VPN interface index the route leaves through.
	pub interface_index: usize,
	/// Whether this is the exit-node default route.
	pub is_exit: bool,
}

const EMPTY_PEER_ROUTE: PeerRoute = PeerRoute {
	peer: 0,
	network: Ipv4Addr::ZERO,
	prefix_len: 0,
	interface_index: 0,
	is_exit: false,
};

/// Bounded IPv4 route table.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct RouteTable {
	interfaces: [Interface; MAX_INTERFACES],
	count: usize,
	gateway: Ipv4Addr,
	gateway_interface: usize,
	has_gateway: bool,
	peer_routes: [PeerRoute; MAX_PEER_ROUTES],
	peer_count: usize,
	exit_peer: u32,
	exit_interface: usize,
	has_exit: bool,
}

impl RouteTable {
	/// An empty route table.
	pub fn new() -> RouteTable {
		RouteTable {
			interfaces: [Interface::EMPTY; MAX_INTERFACES],
			count: 0,
			gateway: Ipv4Addr::ZERO,
			gateway_interface: 0,
			has_gateway: false,
			peer_routes: [EMPTY_PEER_ROUTE; MAX_PEER_ROUTES],
			peer_count: 0,
			exit_peer: 0,
			exit_interface: 0,
			has_exit: false,
		}
	}

	/// Number of per-peer VPN routes.
	pub fn peer_route_count(&self) -> usize {
		self.peer_count
	}

	/// Add a per-peer VPN route on `interface_index`; answers `DuplicatePeer`
	/// when the peer already has a route and `Full` when the table is full.
	pub fn add_peer_route(
		&mut self,
		peer: u32,
		network: Ipv4Addr,
		prefix_len: u8,
		interface_index: usize,
	) -> Result<(), RouteError> {
		if prefix_len > 32 {
			return Err(RouteError::InvalidPrefix);
		}
		if interface_index >= self.count {
			return Err(RouteError::NoInterface);
		}
		if peer == 0 {
			return Err(RouteError::InvalidAddress);
		}
		for i in 0..self.peer_count {
			if self.peer_routes[i].peer == peer {
				return Err(RouteError::DuplicatePeer);
			}
		}
		if self.peer_count >= MAX_PEER_ROUTES {
			return Err(RouteError::Full);
		}
		self.peer_routes[self.peer_count] = PeerRoute {
			peer,
			network,
			prefix_len,
			interface_index,
			is_exit: false,
		};
		self.peer_count += 1;
		Ok(())
	}

	/// Make `peer` the exit node: its default route (prefix 0) is returned for
	/// any destination no interface or peer prefix matches.
	pub fn set_exit_node(&mut self, peer: u32, interface_index: usize) -> Result<(), RouteError> {
		if interface_index >= self.count {
			return Err(RouteError::NoInterface);
		}
		if peer == 0 {
			return Err(RouteError::InvalidAddress);
		}
		self.exit_peer = peer;
		self.exit_interface = interface_index;
		self.has_exit = true;
		Ok(())
	}

	/// Remove the exit-node default route.
	pub fn clear_exit_node(&mut self) {
		self.has_exit = false;
		self.exit_peer = 0;
		self.exit_interface = 0;
	}

	/// The per-peer route for `dest`: the longest-prefix peer route that
	/// contains it, else the exit-node default route when one is set.
	pub fn lookup_peer(&self, dest: Ipv4Addr) -> Option<PeerRoute> {
		let mut best: Option<PeerRoute> = None;
		let mut default_peer: Option<PeerRoute> = None;
		for i in 0..self.peer_count {
			let route = self.peer_routes[i];
			if !prefix_contains(route.network, route.prefix_len, dest) {
				continue;
			}
			if route.prefix_len == 0 {
				default_peer = Some(route);
				continue;
			}
			let better = match best {
				None => true,
				Some(current) => route.prefix_len > current.prefix_len,
			};
			if better {
				best = Some(route);
			}
		}
		if best.is_some() {
			return best;
		}
		if self.has_exit {
			let exit_interface = self.exit_interface;
			return Some(PeerRoute {
				peer: self.exit_peer,
				network: Ipv4Addr::ZERO,
				prefix_len: 0,
				interface_index: exit_interface,
				is_exit: true,
			});
		}
		default_peer
	}

	/// Number of interfaces.
	pub fn interface_count(&self) -> usize {
		self.count
	}

	/// Add an interface; answers its index.
	pub fn add_interface(&mut self, ip: Ipv4Addr, prefix_len: u8, mtu: u32) -> Result<usize, RouteError> {
		if prefix_len > 32 {
			return Err(RouteError::InvalidPrefix);
		}
		if ip.is_zero() {
			return Err(RouteError::InvalidAddress);
		}
		if mtu == 0 {
			return Err(RouteError::BadLength);
		}
		if self.count >= MAX_INTERFACES {
			return Err(RouteError::Full);
		}
		let index = self.count;
		self.interfaces[index] = Interface { ip, prefix_len, mtu };
		self.count += 1;
		Ok(index)
	}

	/// The interface at `index`, if any.
	pub fn interface(&self, index: usize) -> Option<&Interface> {
		if index < self.count {
			Some(&self.interfaces[index])
		}
		else {
			None
		}
	}

	/// Set the default gateway reached through `interface_index`.
	pub fn set_gateway(&mut self, gateway: Ipv4Addr, interface_index: usize) -> Result<(), RouteError> {
		if interface_index >= self.count {
			return Err(RouteError::NoInterface);
		}
		if gateway.is_zero() {
			return Err(RouteError::InvalidAddress);
		}
		self.gateway = gateway;
		self.gateway_interface = interface_index;
		self.has_gateway = true;
		Ok(())
	}

	/// The default gateway, when one is set.
	pub fn gateway(&self) -> Option<Ipv4Addr> {
		if self.has_gateway {
			Some(self.gateway)
		}
		else {
			None
		}
	}

	/// Longest-prefix-match lookup for `dest`: interface prefixes, per-peer VPN
	/// routes and the exit-node default route all compete, then the gateway.
	pub fn lookup(&self, dest: Ipv4Addr) -> Result<Route, RouteError> {
		if self.count == 0 {
			return Err(RouteError::NoInterface);
		}
		let mut best: Option<(usize, u8)> = None;
		let mut i = 0;
		while i < self.count {
			let iface = self.interfaces[i];
			if iface.contains(dest) {
				let better = match best {
					None => true,
					Some((_, len)) => iface.prefix_len > len,
				};
				if better {
					best = Some((i, iface.prefix_len));
				}
			}
			i += 1;
		}
		if let Some(peer_route) = self.lookup_peer(dest) {
			let wins = match best {
				None => true,
				Some((_, len)) => peer_route.prefix_len > len,
			};
			if wins {
				return Ok(Route {
					next_hop: dest,
					interface_index: peer_route.interface_index,
					on_link: true,
					prefix_len: peer_route.prefix_len,
				});
			}
		}
		if let Some((index, len)) = best {
			return Ok(Route { next_hop: dest, interface_index: index, on_link: true, prefix_len: len });
		}
		if self.has_gateway {
			return Ok(Route {
				next_hop: self.gateway,
				interface_index: self.gateway_interface,
				on_link: false,
				prefix_len: 0,
			});
		}
		Err(RouteError::NoRoute)
	}
}

fn prefix_contains(network: Ipv4Addr, prefix_len: u8, dest: Ipv4Addr) -> bool {
	if prefix_len == 0 {
		return true;
	}
	let mask: u32 = if prefix_len >= 32 { 0xffff_ffff } else { !(0xffff_ffffu32 >> prefix_len) };
	(network.to_u32() & mask) == (dest.to_u32() & mask)
}

#[cfg(test)]
mod tests {
	use super::*;

	const MAC_A: MacAddr = MacAddr::new([ 0x02, 0x00, 0x00, 0x00, 0x00, 0x01 ]);
	const MAC_B: MacAddr = MacAddr::new([ 0x02, 0x00, 0x00, 0x00, 0x00, 0x02 ]);

	fn ip(a: u8, b: u8, c: u8, d: u8) -> Ipv4Addr {
		Ipv4Addr::new([ a, b, c, d ])
	}

	#[test]
	fn arp_request_and_reply_round_trip() {
		let req = ArpPacket::request(MAC_A, ip(192, 168, 1, 10), ip(192, 168, 1, 20));
		let mut buf = [0u8; ARP_PACKET_LEN];
		let written = encode_arp(&req, &mut buf).expect("request encodes");
		assert_eq!(written, ARP_PACKET_LEN);
		let back = decode_arp(&buf).expect("request decodes");
		assert_eq!(back, req);
		assert_eq!(back.op, ARP_OP_REQUEST);
		assert_eq!(back.sender_mac, MAC_A);
		assert_eq!(back.target_mac, MacAddr::ZERO);
		assert_eq!(back.target_ip, ip(192, 168, 1, 20));

		let rep = ArpPacket::reply(MAC_B, ip(192, 168, 1, 20), MAC_A, ip(192, 168, 1, 10));
		let mut buf2 = [0u8; ARP_PACKET_LEN];
		encode_arp(&rep, &mut buf2).expect("reply encodes");
		let back2 = decode_arp(&buf2).expect("reply decodes");
		assert_eq!(back2, rep);
		assert_eq!(back2.op, ARP_OP_REPLY);
		assert_eq!(back2.sender_mac, MAC_B);
		assert_eq!(back2.target_mac, MAC_A);
	}

	#[test]
	fn malformed_arp_packets_are_refused() {
		let good = ArpPacket::request(MAC_A, ip(10, 0, 0, 1), ip(10, 0, 0, 2));
		let mut buf = [0u8; ARP_PACKET_LEN];
		encode_arp(&good, &mut buf).expect("encodes");

		// Truncated.
		assert_eq!(decode_arp(&buf[..20]), Err(RouteError::Truncated));

		// Wrong hardware type.
		let mut bad = buf;
		bad[0..2].copy_from_slice(&6u16.to_be_bytes());
		assert_eq!(decode_arp(&bad), Err(RouteError::WrongType));

		// Wrong protocol type.
		let mut bad2 = buf;
		bad2[2..4].copy_from_slice(&0x86ddu16.to_be_bytes());
		assert_eq!(decode_arp(&bad2), Err(RouteError::WrongType));

		// Wrong address lengths.
		let mut bad3 = buf;
		bad3[4] = 8;
		assert_eq!(decode_arp(&bad3), Err(RouteError::WrongType));
		let mut bad4 = buf;
		bad4[5] = 16;
		assert_eq!(decode_arp(&bad4), Err(RouteError::WrongType));

		// Unsupported operation.
		let mut bad5 = buf;
		bad5[6..8].copy_from_slice(&9u16.to_be_bytes());
		assert_eq!(decode_arp(&bad5), Err(RouteError::UnsupportedOp));

		// Zero sender IP.
		let mut bad6 = buf;
		bad6[14..18].copy_from_slice(&[0, 0, 0, 0]);
		assert_eq!(decode_arp(&bad6), Err(RouteError::ZeroSender));

		// Encoding refuses the same faults and a short output buffer.
		let bad_packet = ArpPacket { op: 7, ..good };
		let mut small = [0u8; ARP_PACKET_LEN];
		assert_eq!(encode_arp(&bad_packet, &mut small), Err(RouteError::UnsupportedOp));
		let zero_sender = ArpPacket { sender_ip: Ipv4Addr::ZERO, ..good };
		assert_eq!(encode_arp(&zero_sender, &mut small), Err(RouteError::ZeroSender));
		assert_eq!(encode_arp(&good, &mut small[..10]), Err(RouteError::Truncated));
	}

	#[test]
	fn ethernet_header_and_arp_frame_round_trip() {
		let header = EthHeader { dst: MacAddr::BROADCAST, src: MAC_A, ethertype: ETHERTYPE_ARP };
		let mut hbuf = [0u8; ETH_HEADER_LEN];
		assert_eq!(encode_eth_header(&header, &mut hbuf), Ok(ETH_HEADER_LEN));
		assert_eq!(parse_eth_header(&hbuf), Ok(header));
		assert_eq!(parse_eth_header(&hbuf[..8]), Err(RouteError::Truncated));

		let packet = ArpPacket::request(MAC_A, ip(10, 1, 1, 1), ip(10, 1, 1, 2));
		let mut frame = [0u8; ARP_FRAME_LEN];
		let written = build_arp_frame(MacAddr::BROADCAST, MAC_A, &packet, &mut frame).expect("frame builds");
		assert_eq!(written, ARP_FRAME_LEN);
		let (eth, decoded) = parse_arp_frame(&frame).expect("frame parses");
		assert_eq!(eth.ethertype, ETHERTYPE_ARP);
		assert_eq!(eth.dst, MacAddr::BROADCAST);
		assert_eq!(eth.src, MAC_A);
		assert_eq!(decoded, packet);
		assert_eq!(parse_arp_frame(&frame[..20]), Err(RouteError::Truncated));

		let mut wrong = frame;
		wrong[12..14].copy_from_slice(&ETHERTYPE_IPV4.to_be_bytes());
		assert_eq!(parse_arp_frame(&wrong), Err(RouteError::WrongType));
		assert_eq!(build_arp_frame(MAC_A, MAC_B, &packet, &mut frame[..20]), Err(RouteError::Truncated));
	}

	#[test]
	fn arp_cache_insert_lookup_touch_and_expiry() {
		let mut cache = ArpCache::with_ttl(1000);
		assert!(cache.is_empty());
		let a = ip(192, 168, 1, 1);
		let b = ip(192, 168, 1, 2);
		cache.insert(a, MAC_A, 10_000).expect("insert");
		cache.insert(b, MAC_B, 10_100).expect("insert");
		assert_eq!(cache.len(), 2);
		assert_eq!(cache.entry_ip(0), Some(a));
		assert_eq!(cache.entry_ip(1), Some(b));

		// Lookup touches the entry: a later lookup inside the refreshed window
		// still succeeds.
		assert_eq!(cache.lookup(a, 10_500), Some(MAC_A));
		assert_eq!(cache.lookup(a, 11_200), Some(MAC_A));
		assert_eq!(cache.lookup(b, 12_000), None); // b last seen at 10_100
		assert_eq!(cache.len(), 1);

		// Update refreshes the mapping in place, keeping its slot.
		cache.insert(a, MAC_B, 11_300).expect("update");
		assert_eq!(cache.len(), 1);
		assert_eq!(cache.peek(a, 11_400), Some(MAC_B));
		assert_eq!(cache.touch(a, 11_500), true);
		assert_eq!(cache.touch(b, 11_500), false);

		// Expiry boundary: at updated + ttl the entry is gone.
		let mut cache2 = ArpCache::with_ttl(500);
		cache2.insert(a, MAC_A, 0).expect("insert");
		assert_eq!(cache2.peek(a, 499), Some(MAC_A));
		assert_eq!(cache2.peek(a, 500), None);
		assert_eq!(cache2.expire(500), 1);
		assert!(cache2.is_empty());

		// Zero IPs are refused.
		let mut cache3 = ArpCache::new();
		assert_eq!(cache3.insert(Ipv4Addr::ZERO, MAC_A, 0), Err(RouteError::ZeroSender));
		cache3.insert(a, MAC_A, 0).expect("insert");
		cache3.clear();
		assert!(cache3.is_empty());
	}

	#[test]
	fn arp_cache_full_table_and_pending_list() {
		let mut cache = ArpCache::new();
		for i in 0..MAX_ENTRIES {
			let addr = ip(10, 0, 0, (i + 1) as u8);
			cache.insert(addr, MacAddr::new([ 0x02, 0, 0, 0, 0, (i + 1) as u8 ]), 1000).expect("insert");
		}
		assert_eq!(cache.len(), MAX_ENTRIES);
		assert_eq!(cache.insert(ip(10, 9, 9, 9), MAC_A, 1000), Err(RouteError::Full));
		// Updating an existing entry still works when full.
		cache.insert(ip(10, 0, 0, 1), MAC_B, 1001).expect("update when full");
		assert_eq!(cache.peek(ip(10, 0, 0, 1), 1001), Some(MAC_B));

		// Deterministic iteration order is insertion order.
		assert_eq!(cache.entry_ip(0), Some(ip(10, 0, 0, 1)));
		assert_eq!(cache.entry_ip(MAX_ENTRIES - 1), Some(ip(10, 0, 0, MAX_ENTRIES as u8)));
		assert_eq!(cache.entries().len(), MAX_ENTRIES);

		let mut pending = ArpCache::new();
		let target = ip(192, 168, 5, 5);
		pending.pending_add(target, 100).expect("queue");
		pending.pending_add(target, 200).expect("repeat keeps one");
		assert_eq!(pending.pending_len(), 1);
		assert!(pending.pending_contains(target));
		assert_eq!(pending.pending()[0].since_ms, 100);
		assert!(pending.pending_remove(target));
		assert!(!pending.pending_contains(target));
		assert!(!pending.pending_remove(target));
		assert_eq!(pending.pending_add(Ipv4Addr::ZERO, 1), Err(RouteError::ZeroSender));
		for i in 0..MAX_PENDING {
			pending.pending_add(ip(172, 16, 0, (i + 1) as u8), 1).expect("queue");
		}
		assert_eq!(pending.pending_add(ip(172, 16, 9, 9), 1), Err(RouteError::Full));
	}

	#[test]
	fn route_longest_prefix_match_on_link_and_gateway() {
		let mut table = RouteTable::new();
		assert_eq!(table.interface_count(), 0);
		let i0 = table.add_interface(ip(192, 168, 1, 2), 24, 1500).expect("add interface");
		assert_eq!(i0, 0);
		let i1 = table.add_interface(ip(10, 0, 0, 2), 8, 1500).expect("add interface");
		assert_eq!(i1, 1);
		let i2 = table.add_interface(ip(10, 0, 5, 2), 24, 1400).expect("add interface");
		assert_eq!(i2, 2);

		// On-link at /24.
		let r = table.lookup(ip(192, 168, 1, 77)).expect("on-link route");
		assert!(r.on_link);
		assert_eq!(r.interface_index, 0);
		assert_eq!(r.prefix_len, 24);
		assert_eq!(r.next_hop, ip(192, 168, 1, 77));
		assert_eq!(r.arp_target(), ip(192, 168, 1, 77));

		// Longest prefix wins: 10.0.5.9 matches /8 and /24, the /24 wins.
		let r2 = table.lookup(ip(10, 0, 5, 9)).expect("longest prefix");
		assert!(r2.on_link);
		assert_eq!(r2.interface_index, 2);
		assert_eq!(r2.prefix_len, 24);
		assert_eq!(r2.next_hop, ip(10, 0, 5, 9));

		// A /8 destination only matches the /8 interface.
		let r3 = table.lookup(ip(10, 9, 9, 9)).expect("/8 match");
		assert_eq!(r3.interface_index, 1);
		assert_eq!(r3.prefix_len, 8);

		// No match and no gateway: NoRoute.
		assert_eq!(table.lookup(ip(8, 8, 8, 8)), Err(RouteError::NoRoute));

		// With a gateway, an unmatched destination goes through it.
		table.set_gateway(ip(192, 168, 1, 1), 0).expect("set gateway");
		assert_eq!(table.gateway(), Some(ip(192, 168, 1, 1)));
		let r4 = table.lookup(ip(8, 8, 8, 8)).expect("default gateway route");
		assert!(!r4.on_link);
		assert_eq!(r4.interface_index, 0);
		assert_eq!(r4.next_hop, ip(192, 168, 1, 1));
		assert_eq!(r4.prefix_len, 0);
		assert_eq!(r4.arp_target(), ip(192, 168, 1, 1));
	}

	#[test]
	fn route_refuses_invalid_prefix_zero_interfaces_and_missing_gateway_interface() {
		let mut empty = RouteTable::new();
		assert_eq!(empty.lookup(ip(1, 2, 3, 4)), Err(RouteError::NoInterface));
		assert_eq!(empty.set_gateway(ip(192, 168, 1, 1), 0), Err(RouteError::NoInterface));

		let mut table = RouteTable::new();
		assert_eq!(table.add_interface(ip(192, 168, 1, 2), 33, 1500), Err(RouteError::InvalidPrefix));
		assert_eq!(table.add_interface(Ipv4Addr::ZERO, 24, 1500), Err(RouteError::InvalidAddress));
		assert_eq!(table.add_interface(ip(192, 168, 1, 2), 24, 0), Err(RouteError::BadLength));

		table.add_interface(ip(192, 168, 1, 2), 24, 1500).expect("add");
		assert_eq!(table.set_gateway(Ipv4Addr::ZERO, 0), Err(RouteError::InvalidAddress));
		assert_eq!(table.set_gateway(ip(192, 168, 1, 1), 5), Err(RouteError::NoInterface));

		for i in 0..(MAX_INTERFACES - 1) {
			table.add_interface(ip(10, 0, (i + 1) as u8, 1), 24, 1500).expect("add");
		}
		assert_eq!(table.interface_count(), MAX_INTERFACES);
		assert_eq!(table.add_interface(ip(172, 16, 0, 1), 24, 1500), Err(RouteError::Full));

		// A /32 host route and a /0 interface mask both resolve.
		let mut table2 = RouteTable::new();
		let host = table2.add_interface(ip(203, 0, 113, 7), 32, 1500).expect("host iface");
		let r = table2.lookup(ip(203, 0, 113, 7)).expect("/32 match");
		assert_eq!(r.interface_index, host);
		assert_eq!(r.prefix_len, 32);
		assert_eq!(table2.lookup(ip(203, 0, 113, 8)), Err(RouteError::NoRoute));
		assert_eq!(table2.interface(host).map(|i| i.mtu), Some(1500));
		assert_eq!(table2.interface(99), None);
	}
}
